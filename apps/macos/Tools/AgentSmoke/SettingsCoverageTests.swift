@testable import Talos
import CryptoKit
import Foundation

private func requirePreferences(_ condition: Bool, _ detail: String) throws {
    if !condition { throw AgentSmoke.Failure(detail) }
}

@MainActor
func checkSettingsCoverage(home: URL) async throws {
    guard let isolated = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
          WorkspacePath.canonical(URL(fileURLWithPath: isolated)) == WorkspacePath.canonical(home),
          ProcessInfo.processInfo.environment["TALOS_POLICY_PUBLIC_KEY"] == nil else {
        throw AgentSmoke.Failure("Settings checks require a disposable home without policy overrides.")
    }
    let suite = "talos.preferences." + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw AgentSmoke.Failure("Preferences suite") }
    defer { defaults.removePersistentDomain(forName: suite) }
    try checkPreferenceFiles(home: home, suite: suite, defaults: defaults)
    try checkPreferencePersistence(home: home, defaults: defaults)
    try await checkCredentialLifecycle(defaults: defaults)
    try checkProviderCapabilities()
    try await checkTokenRequests()
    print("PASS isolated preferences, managed policies, credential lifecycle, model capabilities and provider counts")
}

private func checkPreferenceFiles(home: URL, suite: String, defaults: UserDefaults) throws {
    let file = home.appendingPathComponent("policy.json")
    let preferences = home.appendingPathComponent("managed.plist")
    let environment = ["TALOS_MANAGED_PREFS_FILE": preferences.path]
    func read() -> ManagedPreferencesResult? {
        ManagedPolicyLoader.loadManagedPreferences(environment: environment)
    }
    func propertyList(_ object: [String: Any]) throws {
        try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0).write(to: preferences)
    }
    try requirePreferences(ManagedPolicyLoader.load(url: file).error != nil, "Unreadable policy")
    try requirePreferences(read()?.error != nil, "Missing preferences file")
    try propertyList(["unrelated": "value"])
    try requirePreferences(read() == nil, "Unrelated preference became a policy")
    let wrapped = #"{"enableShell":false,"name":"Institution"}"#
    for (key, raw) in [("ManagedPolicy", ["enableShell": false] as Any), ("Policy", wrapped), ("policy", Data(wrapped.utf8))] {
        try propertyList([key: raw])
        let result = read()
        try requirePreferences(result?.policy?.enableShell == false && result?.error == nil, "Wrapped policy \(key)")
    }
    let invalid: [[String: Any]] = [
        ["Policy": 1], ["policy": "not JSON"], ["ManagedPolicy": ["model": Date()]],
        ["enableShell": "false"], ["model": Data([1])]
    ]
    for object in invalid {
        try propertyList(object)
        let result = ManagedPolicyLoader.load(paths: [], preferences: read())
        try requirePreferences(result.policy == nil && result.error != nil, "Invalid managed preferences accepted")
    }
    defaults.set(["model": "managed-model"], forKey: "ManagedPolicy")
    let domain = ManagedPolicyLoader.loadManagedPreferences(environment: ["TALOS_MANAGED_PREFS_DOMAIN": suite])
    try requirePreferences(domain?.policy?.model == "managed-model", "Managed domain")
    defaults.removeObject(forKey: "ManagedPolicy")
    try Data(wrapped.utf8).write(to: preferences)
    let managed = read()
    let mdm = ManagedPolicyLoader.load(paths: [], preferences: managed)
    try requirePreferences(mdm.policy?.name == "Institution" && !mdm.verifiedSignature, "MDM alone")
    let local = ManagedPolicy(name: "Personal", network: false, enableShell: true)
    let payload = try JSONEncoder().encode(local)
    try payload.write(to: file)
    let paths = [home.appendingPathComponent("missing").path, file.path]
    let merged = ManagedPolicyLoader.load(paths: paths, preferences: managed)
    try requirePreferences(merged.policy?.enableShell == false && merged.policy?.network == false &&
                           merged.sourcePath?.contains(file.path) == true, "MDM should override only specified fields")
    try requirePreferences(ManagedPolicyLoader.load(paths: paths, preferences: nil).policy == local, "Local policy")
    for text in ["[]", #"{"provider":1}"#, #"{"payload":"a"}"#, #"{"payload":"?","signature":"?"}"#] {
        try Data(text.utf8).write(to: file)
        try requirePreferences(ManagedPolicyLoader.load(url: file).error != nil, "Invalid policy or envelope accepted")
    }
    let signer = Curve25519.Signing.PrivateKey()
    func encode(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    func sign(_ bytes: Data) throws {
        let envelope = ["payload": encode(bytes), "signature": encode(try signer.signature(for: bytes))]
        try JSONEncoder().encode(envelope).write(to: file)
    }
    try sign(payload)
    try requirePreferences(ManagedPolicyLoader.load(url: file).error != nil, "Missing policy key")
    let publicFile = home.appendingPathComponent("policy.pub")
    try Data(encode(signer.publicKey.rawRepresentation).utf8).write(to: publicFile)
    let signed = ManagedPolicyLoader.load(paths: paths, preferences: managed)
    try requirePreferences(signed.verifiedSignature && signed.policy == merged.policy && signed.error == nil,
                           "Signed policy merge or base64url decoding")
    try sign(Data("[]".utf8))
    let wrongType = ManagedPolicyLoader.load(url: file)
    try requirePreferences(wrongType.policy == nil && wrongType.error != nil, "Signed invalid policy applied")
}

@MainActor
private func checkPreferencePersistence(home: URL, defaults: UserDefaults) throws {
    defaults.set(Double.nan, forKey: "temperature")
    defaults.set(Double.nan, forKey: "compactionThreshold")
    defaults.set(Double.nan, forKey: "transcriptFontSize")
    let settings = SettingsStore(defaults: defaults)
    try requirePreferences(settings.temperature == 0.7 && settings.compactionThreshold == 0.8 &&
                           settings.transcriptFontSize == 14, "Non-finite stored settings")
    settings.appearance = .dark
    settings.automaticChatTitles = false
    settings.workspacePath = home.path
    settings.goalRoundLimit = 64
    settings.maxToolSteps = 10
    settings.networkAccess = true
    settings.approvalPolicy = .never
    settings.sandboxMode = .fullAccess
    settings.autoCompact = false
    settings.compactionThreshold = 0.9
    settings.branchPrefix = "fixture/"
    settings.speed = .fast
    settings.temperature = 0.5
    settings.keepAlive = "2m"
    settings.localURL = "http://127.0.0.1:9988"
    settings.openCodeBase = "https://code.invalid"
    settings.openAIBase = "https://openai.invalid"
    settings.anthropicBase = "https://anthropic.invalid"
    settings.geminiBase = "https://gemini.invalid"
    for provider in Provider.allCases { settings.setModel("fixture-" + provider.rawValue, for: provider) }
    settings.pluginCatalogURL = "https://catalog.invalid"
    settings.pluginCatalogPublicKey = "fixture"
    settings.browserCDPEndpoint = "http://127.0.0.1:9000"
    settings.githubAPIBase = "https://github.invalid"
    settings.customGesturesEnabled = true
    settings.gesturesRequireOption = false
    settings.gestureSwipeLeft = .previousTask
    settings.gestureSwipeRight = .nextTask
    settings.gestureSwipeUp = .toggleInspector
    settings.gestureSwipeDown = .quickSwitcher
    settings.transcriptFontSize = 17
    let switches: [ReferenceWritableKeyPath<SettingsStore, Bool>] = [
        \.enableShell, \.enableFileEdits, \.enableComputerUse, \.enableWeb, \.enableBrowser, \.enablePlan, \.autoReviewTools,
        \.enableLSP, \.enableSemanticIndex, \.sidebarShowCounts, \.sidebarShowPreviews, \.exactProviderTokenCounting,
        \.chronicleEnabled, \.chronicleSuggestionsEnabled, \.menuBarEnabled, \.notifyOnFinish, \.completionSound
    ]
    for key in switches { settings[keyPath: key].toggle() }
    let choice = ModelChoice(provider: .openAI, id: "choice")
    let other = ModelChoice(provider: .local, id: choice.id)
    settings.setReasoning("high", for: choice)
    settings.setVisionOverride(false, for: choice)
    settings.setContextWindowOverride(4096, for: choice)
    let one = MCPServerConfig(name: "one", enabled: false)
    let two = MCPServerConfig(name: "two", enabled: false)
    settings.addMCPServer(one)
    settings.importMCPServers([one, two, two])
    settings.importMCPServers([two])
    settings.setMCPEnabled(two, true)

    let copy = SettingsStore(defaults: defaults)
    try requirePreferences(copy.appearance == .dark && !copy.automaticChatTitles && copy.workspacePath == home.path &&
                           copy.goalRoundLimit == 64 && !copy.autoCompact && copy.compactionThreshold == 0.9 &&
                           copy.branchPrefix == "fixture/" && copy.transcriptFontSize == 17, "Personal preferences round trip")
    try requirePreferences(copy.customGesturesEnabled && !copy.gesturesRequireOption && copy.gestureSwipeLeft == .previousTask &&
                           copy.gestureSwipeRight == .nextTask && copy.gestureSwipeDown == .quickSwitcher &&
                           copy.gestureSwipeUp == .toggleInspector, "Gesture settings round trip")
    try requirePreferences(copy.pluginCatalogURL == settings.pluginCatalogURL && copy.pluginCatalogPublicKey == "fixture" &&
                           copy.githubAPIBase == settings.githubAPIBase && copy.browserCDPEndpoint == settings.browserCDPEndpoint,
                           "Service settings round trip")
    for provider in Provider.allCases {
        try requirePreferences(copy.baseURL(for: provider) == settings.baseURL(for: provider) &&
                               copy.model(for: provider) == settings.model(for: provider), "Provider settings round trip")
    }
    for key in switches {
        try requirePreferences(copy[keyPath: key] == settings[keyPath: key], "Boolean setting round trip")
    }
    try requirePreferences(copy.speed == .fast && copy.temperature == 0.5 && copy.keepAlive == "2m" &&
                           copy.reasoningValue(for: choice) == "high" && copy.visionOverride(for: choice) == false &&
                           copy.contextWindowOverride(for: choice) == 4096 && copy.visionOverride(for: other) == nil,
                           "Generation settings or model identity")
    try requirePreferences(copy.mcpServers.map(\.name) == ["one", "two"] && copy.mcpServers.last?.enabled == true,
                           "MCP import deduplication or enablement")
    let managed = ManagedPolicy(sandbox: .readOnly, approval: .onRequest, network: false,
                                enableShell: true, enableFileEdits: true, enableComputerUse: true, enableWeb: true,
                                enableBrowser: true, enablePlan: true, autoReview: true, maxToolSteps: 50, mcpServers: [one])
    copy.applyManagedPolicy(managed)
    copy.networkAccess = true
    copy.maxToolSteps = 2
    copy.sandboxMode = .fullAccess
    copy.approvalPolicy = .never
    copy.addMCPServer(two)
    copy.importMCPServers([two])
    copy.removeMCPServer(one)
    copy.setMCPEnabled(one, true)
    for key in switches.prefix(7) {
        copy[keyPath: key] = false
        try requirePreferences(copy[keyPath: key], "Locked tool setting was changed")
    }
    try requirePreferences(copy.maxToolSteps == 24 && !copy.networkAccess && copy.approvalPolicy == .onRequest &&
                           copy.sandboxMode == .readOnly && copy.mcpServers == [one], "Locked settings changed")
    copy.applyManagedPolicy(ManagedPolicy(enableShell: true, maxToolSteps: -5))
    try requirePreferences(copy.maxToolSteps == 1 && copy.networkAccess && copy.mcpServers == settings.mcpServers &&
                           copy.sandboxMode == .fullAccess && copy.approvalPolicy == .never, "Partial policy removal")
    copy.clearManagedPolicy()
    try requirePreferences(copy.maxToolSteps == 10 && !copy.enableShell, "Personal settings after policy removal")
    copy.removeMCPServer(one)
    copy.setReasoning(nil, for: choice)
    copy.setContextWindowOverride(0, for: choice)
    copy.setVisionOverride(nil, for: choice)
    copy.setReasoning("medium", for: other)
    copy.resetGeneration()
    let final = SettingsStore(defaults: defaults)
    try requirePreferences(final.reasoningByModel.isEmpty && final.contextWindowOverrides.isEmpty && final.visionOverrides.isEmpty &&
                           final.speed == .balanced && final.temperature == 0.7 && final.keepAlive == "30m" &&
                           final.mcpServers.map(\.id) == [two.id], "Reset or deletion did not persist")
}

private actor FixtureKeys {
    var values: [String: String] = [:]
    var writes = 0
    func read(_ account: String) throws -> String? {
        if account == Provider.anthropic.keyAccount { throw CocoaError(.fileReadNoPermission) }
        return values[account]
    }
    func save(_ value: String, _ account: String) {
        values[account] = value
        writes += 1
    }
    func delete(_ account: String) { values[account] = nil }
}

@MainActor
private func checkCredentialLifecycle(defaults: UserDefaults) async throws {
    let keys = FixtureKeys()
    let access = SettingsStore.CredentialAccess(
        read: { try await keys.read($0) }, save: { await keys.save($0, $1) }, delete: { await keys.delete($0) }
    )
    let settings = SettingsStore(defaults: defaults, credentials: access)
    try await settings.saveKey("ignored", for: .local)
    try await settings.saveKey(" \n", for: .openAI)
    try await settings.saveKey("  example\n", for: .openAI)
    try await settings.saveKey("example", for: .openAI)
    try requirePreferences(await keys.writes == 1, "Empty, local or duplicate credentials were saved")
    let restored = SettingsStore(defaults: defaults, credentials: access)
    try requirePreferences(restored.key(for: .openAI) == nil, "Unexpected automatic credential access")
    try await restored.loadSavedKey(for: .openAI)
    try requirePreferences(restored.key(for: .openAI) == "example" && restored.savedKeys.contains(.openAI),
                           "Explicit credential retrieval")
    do {
        try await restored.loadSavedKey(for: .anthropic)
        throw AgentSmoke.Failure("Credential read failure hidden")
    } catch is CocoaError {}
    try requirePreferences(restored.inaccessibleKeys.contains(.anthropic) && !restored.isLoadingKeys,
                           "Credential error state")
    try await restored.saveKey("replacement", for: .anthropic)
    try requirePreferences(!restored.inaccessibleKeys.contains(.anthropic), "Inaccessible status after replacement")
    restored.useOpenCodeLogin("session")
    restored.rejectOpenCodeKey("previous")
    try requirePreferences(restored.usingOpenCodeLogin && !restored.openCodeRejected, "Rejected an unrelated login")
    restored.rejectOpenCodeKey("session")
    try requirePreferences(!restored.usingOpenCodeLogin && restored.openCodeRejected, "Rejected login still active")
    try await restored.saveKey("replacement", for: .openCode)
    try requirePreferences(!restored.openCodeRejected && restored.savedKeys.contains(.openCode), "Replacement key rejected")
    restored.useOpenCodeLogin("temporary")
    try await restored.clearKey(for: .openCode)
    try requirePreferences(!restored.usingOpenCodeLogin && restored.key(for: .openCode) == nil,
                           "Clearing the key left a stale OpenCode login indicator")
    try await restored.clearKey(for: .openAI)
    try await restored.clearKey(for: .anthropic)
    try requirePreferences(await keys.values.isEmpty && restored.savedKeys.isEmpty, "Deleted keys remain")
}

private func checkProviderCapabilities() throws {
    let cases: [(Provider, String, Int?, String?, Bool)] = [
        (.openAI, "GPT-5", 400_000, "medium", true), (.openAI, "gpt-4.1", 1_047_576, nil, true),
        (.openAI, "gpt-4o", 128_000, nil, true), (.openAI, "o3", 200_000, "medium", false),
        (.openAI, "unknown", nil, nil, false), (.anthropic, "claude-sonnet-4", 200_000, "off", true),
        (.anthropic, "claude-3-haiku", 200_000, nil, true), (.gemini, "Gemini-2.5", 1_048_576, nil, true),
        (.gemini, "gemini-1.5", 1_000_000, nil, true), (.gemini, "unknown", nil, nil, false),
        (.openCode, "vision", nil, nil, true), (.openCode, "unknown", nil, nil, false)
    ]
    for (provider, model, limit, reasoning, vision) in cases {
        let info = ModelCatalog.capabilities(for: .init(provider: provider, id: model), ollama: nil)
        try requirePreferences(info.contextWindow == limit && info.defaultReasoning == reasoning &&
                               info.supportsVision == vision && !info.summary.isEmpty, "Capability fallback for \(model)")
    }
    for efforts in [["low", "medium", "high"], ["high", "low"]] {
        let model = OpenCodeModel(id: "fixture", name: "Fixture", recommendedAPI: nil, inputModalities: ["image/png"],
                                  reasoningEfforts: efforts, contextLimit: 4096,
                                  chatBaseURL: nil, responsesBaseURL: nil, messagesBaseURL: nil)
        let info = ModelCatalog.capabilities(for: .init(provider: .openCode, id: model.id), ollama: nil, openCode: model)
        try requirePreferences(info.reasoningOptions.map(\.id) == efforts && info.supportsVision && info.contextWindow == 4096 &&
                               info.defaultReasoning == (efforts.contains("medium") ? "medium" : "high"), "OpenCode metadata")
    }
}

/// Used only by the ephemeral count session. All URLs are intercepted, including malformed requests.
private final class CountFixture: URLProtocol {
    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, request.httpMethod == "POST", let object = body() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let result: String
        switch url.path {
        case "/v1/messages/count_tokens":
            guard request.value(forHTTPHeaderField: "x-api-key") == "fixture",
                  request.value(forHTTPHeaderField: "x-opencode-session") == "example",
                  request.value(forHTTPHeaderField: "anthropic-version") != nil,
                  object["tools"] != nil, object["system"] as? String == "instruction",
                  (object["messages"] as? [[String: Any]])?.count == 2 else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            result = #"{"input_tokens":31}"#
        case "/v1beta/models/gemini:countTokens", "/v1/models/gemini:countTokens":
            guard request.value(forHTTPHeaderField: "x-goog-api-key") == "fixture",
                  let payload = object["generateContentRequest"] as? [String: Any],
                  payload["model"] as? String == "models/gemini", payload["systemInstruction"] != nil,
                  payload["tools"] != nil, (payload["contents"] as? [[String: Any]])?.last?["role"] as? String == "model" else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            result = #"{"totalTokens":32}"#
        case "/api/chat":
            guard object["stream"] as? Bool == false, (object["options"] as? [String: Int])?["num_predict"] == 1 else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            result = #"{"prompt_eval_count":33}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let status = url.host == "failed.invalid" ? 503 : 200
        let data = url.host == "invalid.invalid" ? #"{"totalTokens":true,"input_tokens":-1,"prompt_eval_count":1.2}"# : result
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(data.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> [String: Any]? {
        if let data = request.httpBody { return try? JSONSerialization.jsonObject(with: data) as? [String: Any] }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        return try? JSONSerialization.jsonObject(with: stream) as? [String: Any]
    }
}

private func checkTokenRequests() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [CountFixture.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let messages = [ChatMessage(role: .system, text: "instruction"), ChatMessage(role: .user, text: "fixture"),
                    ChatMessage(role: .assistant, text: "response")]
    func count(_ provider: TokenCounterProvider, _ base: String, model: String = "models/gemini",
               key: String = "fixture") async -> ProviderTokenCount? {
        await ProviderTokenCounter.count(messages: messages, provider: provider, model: provider == .gemini ? model : "fixture",
                                         baseURL: base, apiKey: key, tools: .readOnly, isOpenCode: provider == .anthropic,
                                         openCodeSession: "example", session: session)
    }
    let cases: [(TokenCounterProvider, String, Int)] = [
        (.anthropic, "https://fixture.invalid/v1/", 31), (.gemini, "https://fixture.invalid/v1beta/openai/", 32),
        (.gemini, "https://fixture.invalid/v1", 32), (.gemini, "https://v1proxy.invalid", 32),
        (.ollama, "http://fixture.invalid/", 33)
    ]
    for (provider, url, expected) in cases {
        let result = await count(provider, url)
        try requirePreferences(result?.count == expected && result?.method == provider.method, "Token count \(provider) \(url)")
        try requirePreferences(await count(provider, "https://failed.invalid") == nil, "Accepted failed token response")
        try requirePreferences(await count(provider, "https://invalid.invalid") == nil, "Accepted malformed token count")
    }
    try requirePreferences(await count(.gemini, "https://fixture.invalid", model: "models/a/b") == nil, "Invalid model name")
    try requirePreferences(await count(.anthropic, "https://fixture.invalid", key: "") == nil, "Missing provider key")
}
