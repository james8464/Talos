import XCTest

private final class MemoryMCPTokenStore: MCPTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values = [String: MCPOAuthTokens]()
    func load(key: String) -> MCPOAuthTokens? { lock.withLock { values[key] } }
    func save(_ tokens: MCPOAuthTokens, for key: String) { lock.withLock { values[key] = tokens } }
    func delete(key: String) { lock.withLock { values[key] = nil } }
}

final class MCPOAuthTests: XCTestCase {
    private let resource = URL(string: "https://resource.invalid:8443/team/mcp?view=a+b&mode=local")!
    private let store = MemoryMCPTokenStore()
    private let session = MockHTTPProtocol.session()

    override func tearDown() {
        session.invalidateAndCancel()
        MockHTTPProtocol.registry.set { _ in throw URLError(.badServerResponse) }
        super.tearDown()
    }

    private static func query(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    private static func respond(to url: URL, code: String = "example") -> URL? {
        guard let redirect = query(url, "redirect_uri"), var callback = URLComponents(string: redirect) else { return nil }
        callback.queryItems = [
            URLQueryItem(name: "state", value: query(url, "state")),
            URLQueryItem(name: "code", value: code)
        ]
        return callback.url
    }

    private static func form(_ request: URLRequest) throws -> [String: String] {
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = stream.read(&bytes, maxLength: bytes.count)
                guard n > 0 else { break }
                data.append(contentsOf: bytes.prefix(n))
            }
        }
        let raw = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(raw.contains("+"), "Literal plus characters must be escaped in a form")
        var components = URLComponents()
        components.percentEncodedQuery = raw
        var values = [String: String]()
        for item in components.queryItems ?? [] {
            XCTAssertNil(values.updateValue(item.value ?? "", forKey: item.name))
        }
        return values
    }

    func testDiscoveryRegistrationPKCEExchangeCacheAndRejectedTokenRefresh() async throws {
        let target = resource.absoluteString
        let credentials = store
        // Store the outbound challenge and redirect for comparison with the exchange.
        let registration = MemoryMCPTokenStore()
        MockHTTPProtocol.registry.set { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            switch request.url?.absoluteString {
            case "https://resource.invalid/metadata":
                return try MockHTTPResponse(200, ["authorization_servers": ["https://auth.invalid/tenant"]])
            case "https://auth.invalid/.well-known/oauth-authorization-server/tenant",
                 "https://auth.invalid/.well-known/openid-configuration/tenant":
                return try MockHTTPResponse(404, [:])
            case "https://auth.invalid/tenant/.well-known/openid-configuration":
                return try MockHTTPResponse(200, [
                    "authorization_endpoint": "https://auth.invalid/login?locale=en",
                    "token_endpoint": "https://auth.invalid/token",
                    "registration_endpoint": "https://auth.invalid/register"
                ])
            case "https://auth.invalid/register":
                XCTAssertEqual(request.httpMethod, "POST")
                let body = try MockHTTPProtocol.body(request)
                XCTAssertEqual(body["token_endpoint_auth_method"] as? String, "none")
                XCTAssertEqual(body["grant_types"] as? [String], ["authorization_code", "refresh_token"])
                let callback = try XCTUnwrap((body["redirect_uris"] as? [String])?.first)
                XCTAssertEqual(URL(string: callback)?.host, "127.0.0.1")
                XCTAssertEqual(URL(string: callback)?.path, "/callback")
                XCTAssertGreaterThan(URL(string: callback)?.port ?? 0, 0)
                return try MockHTTPResponse(201, ["client_id": "client +&"])
            case "https://auth.invalid/token":
                let form = try Self.form(request)
                XCTAssertEqual(form["resource"], target)
                XCTAssertEqual(form["client_id"], "client +&")
                if form["grant_type"] == "refresh_token" {
                    XCTAssertEqual(form["refresh_token"], "r+&=")
                    XCTAssertNil(form["code"])
                    return try MockHTTPResponse(200, ["access_token": "new"])
                }
                let saved = try XCTUnwrap(registration.load(key: target))
                XCTAssertEqual(form["redirect_uri"], saved.resource)
                XCTAssertEqual(form["grant_type"], "authorization_code")
                XCTAssertEqual(form["code"], "a +&=")
                let verifier = try XCTUnwrap(form["code_verifier"])
                XCTAssertEqual(PKCE.challenge(for: verifier), saved.accessToken)
                XCTAssertFalse(verifier.contains("="))
                XCTAssertTrue((43...128).contains(verifier.count))
                return try MockHTTPResponse(200, [
                    "access_token": "initial", "refresh_token": "r+&=", "expires_in": 3600
                ])
            default:
                XCTFail("Unexpected OAuth request \(String(describing: request.url))")
                throw URLError(.unsupportedURL)
            }
        }
        let oauth = MCPOAuthClient(serverName: "Fixture", store: credentials, session: session) { url in
            XCTAssertEqual(Self.query(url, "resource"), target)
            XCTAssertEqual(Self.query(url, "response_type"), "code")
            XCTAssertEqual(Self.query(url, "client_id"), "client +&")
            XCTAssertEqual(Self.query(url, "code_challenge_method"), "S256")
            XCTAssertEqual(Self.query(url, "locale"), "en")
            XCTAssertNotNil(Self.query(url, "state"))
            guard let challenge = Self.query(url, "code_challenge"), let redirect = Self.query(url, "redirect_uri") else {
                return nil
            }
            registration.save(.init(accessToken: challenge, tokenEndpoint: "", clientID: "", resource: redirect), for: target)
            return Self.respond(to: url, code: "a +&=")
        }
        let initial = await oauth.cachedToken(for: resource)
        XCTAssertNil(initial)
        let token = try await oauth.authorize(resource: resource,
            challenge: #"Bearer realm="tools", Resource_Metadata = "https://resource.invalid/metadata""#)
        XCTAssertEqual(token, "initial")
        let saved = try XCTUnwrap(store.load(key: target))
        XCTAssertEqual(saved.resource, target)
        XCTAssertGreaterThan(saved.expiresAt?.timeIntervalSinceNow ?? 0, 3500)
        let cached = await oauth.cachedToken(for: resource)
        XCTAssertEqual(cached, token)
        let refreshed = try await oauth.authorize(resource: resource, challenge: nil)
        XCTAssertEqual(refreshed, "new")
        XCTAssertEqual(store.load(key: target)?.refreshToken, "r+&=")
        let restored = MCPOAuthClient(serverName: "Fixture", store: store, session: session)
        let persisted = await restored.cachedToken(for: resource)
        XCTAssertEqual(persisted, "new")
    }

    func testExpiringTokenRefreshAndHTTPUnauthorizedRetry() async throws {
        let key = resource.absoluteString
        store.save(.init(accessToken: "expiring", refreshToken: "first", expiresAt: Date().addingTimeInterval(10),
                         tokenEndpoint: "https://auth.invalid/token", clientID: "fixture", resource: key), for: key)
        MockHTTPProtocol.registry.set { request in
            if request.url?.host == "auth.invalid" {
                let form = try Self.form(request)
                switch form["refresh_token"] {
                case "first": return try MockHTTPResponse(200, ["access_token": "stale", "refresh_token": "second"])
                case "second": return try MockHTTPResponse(200, ["access_token": "current"])
                default: throw URLError(.badServerResponse)
                }
            }
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer stale" {
                return try MockHTTPResponse(401, [:])
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer current")
            let body = try MockHTTPProtocol.body(request)
            return try MockHTTPResponse(200, ["id": try XCTUnwrap(body["id"]), "result": ["tools": [["name": "read"]]]])
        }
        let oauth = MCPOAuthClient(serverName: "Fixture", store: store, session: session) { _ in
            XCTFail("A refresh should not open the browser")
            return nil
        }
        let client = MCPHTTPClient(config: .init(name: "Fixture"), endpoint: resource, oauth: oauth, session: session)
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["read"])
        XCTAssertEqual(store.load(key: key)?.refreshToken, "second")
        await client.stop()
        do { _ = try await client.listTools(); XCTFail("Stopped client accepted a request") }
        catch is CancellationError {}
    }

    private func checkAuthorizationError(_ message: String, clientID: String? = "client", accessToken: String = "",
                                         browser: @escaping MCPOAuthClient.Browser = { MCPOAuthTests.respond(to: $0) }) async {
        MockHTTPProtocol.registry.set { request in
            switch request.url?.path {
            case "/.well-known/oauth-protected-resource/team/mcp", "/.well-known/oauth-protected-resource":
                XCTAssertEqual(request.url?.port, 8443)
                return try MockHTTPResponse(404, [:])
            case "/.well-known/oauth-authorization-server":
                XCTAssertEqual(request.url?.port, 8443)
                var metadata = ["authorization_endpoint": "https://auth.invalid/login", "token_endpoint": "https://auth.invalid/token"]
                if clientID != nil { metadata["registration_endpoint"] = "https://auth.invalid/register" }
                return try MockHTTPResponse(200, metadata)
            case "/register":
                return try MockHTTPResponse(200, ["client_id": clientID ?? ""])
            case "/token":
                return try MockHTTPResponse(200, ["access_token": accessToken])
            default: throw URLError(.unsupportedURL)
            }
        }
        let client = MCPOAuthClient(serverName: "Fixture", store: store, session: session, browser: browser)
        do {
            _ = try await client.authorize(resource: resource, challenge: "Bearer")
            XCTFail("Authorization succeeded despite \(message)")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription)
        }
        XCTAssertNil(store.load(key: resource.absoluteString))
    }

    func testRejectedRegistrationAndMalformedCallbackCannotPersistTokens() async {
        await checkAuthorizationError("does not support dynamic", clientID: nil)
        await checkAuthorizationError("no OAuth client ID", clientID: "  ")
        await checkAuthorizationError("cancelled") { _ in nil }
        await checkAuthorizationError("duplicate") { _ in URL(string: "http://127.0.0.1/callback?code=a&code=b") }
        await checkAuthorizationError("access_denied") { _ in URL(string: "http://127.0.0.1/callback?error=access_denied") }
        await checkAuthorizationError("state did not match") { _ in URL(string: "http://127.0.0.1/callback?state=wrong") }
        await checkAuthorizationError("no authorization code") { Self.respond(to: $0, code: "") }
        await checkAuthorizationError("no OAuth access token", accessToken: "   ")
    }

    func testMetadataErrorsAndExpiredCredentialsWithoutRefreshToken() async {
        let key = resource.absoluteString
        store.save(.init(accessToken: "expired", expiresAt: .distantPast,
                         tokenEndpoint: "", clientID: "client", resource: key), for: key)
        let oauth = MCPOAuthClient(serverName: "Fixture", store: store, session: session) { _ in
            XCTFail("Invalid metadata opened a browser")
            return nil
        }
        let cached = await oauth.cachedToken(for: resource)
        XCTAssertNil(cached)
        for (issuer, expected) in [("https://invalid.test?q=a", "issuer URL is invalid"),
                                   ("https://auth.invalid/", "usable OAuth metadata")] {
            MockHTTPProtocol.registry.set { request in
                if request.url?.host == "auth.invalid" { return try MockHTTPResponse(200, ["issuer": issuer]) }
                return try MockHTTPResponse(200, ["authorization_servers": [issuer]])
            }
            do { _ = try await oauth.authorize(resource: resource, challenge: nil); XCTFail("Invalid metadata accepted") }
            catch { XCTAssertTrue(error.localizedDescription.contains(expected)) }
        }
    }

    func testLoopbackReceivesEarlyCallbackAndCancelsPendingWait() async throws {
        let callback = try OAuthCallbackServer()
        try await callback.start()
        defer { callback.cancel() }
        let url = try XCTUnwrap(URL(string: callback.redirectURI + "?code=fixture&state=example"))
        let local = URLSession(configuration: .ephemeral)
        defer { local.invalidateAndCancel() }
        let (data, response) = try await local.data(for: URLRequest(url: url, timeoutInterval: 5))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("Talos"))
        let observed = try await callback.waitForCallback()
        XCTAssertEqual(observed, url)

        let pending = try OAuthCallbackServer()
        try await pending.start()
        let waiter = Task { try await pending.waitForCallback() }
        waiter.cancel()
        do { _ = try await waiter.value; XCTFail("Cancelled waiter completed") }
        catch is CancellationError {}
    }
}
