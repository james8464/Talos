import Foundation
import SwiftUI

@MainActor
final class SettingsStore: ObservableObject {
    struct CredentialAccess {
        let read: (String) async throws -> String?
        let save: (String, String) async throws -> Void
        let delete: (String) async throws -> Void

        static let keychain = Self(read: Keychain.readAsync(account:),
                                   save: Keychain.saveAsync(_:account:),
                                   delete: Keychain.deleteAsync(account:))
    }

    private let defaults: UserDefaults
    private let credentialAccess: CredentialAccess

    @Published var appearance: AppAppearance {
        didSet { defaults.set(appearance.rawValue, forKey: "appearance") }
    }

    @Published var localURL: String { didSet { defaults.set(localURL, forKey: "localURL") } }
    @Published var openCodeBase: String { didSet { defaults.set(openCodeBase, forKey: "openCodeBase") } }
    @Published var openCodeModel: String { didSet { defaults.set(openCodeModel, forKey: "openCodeModel") } }
    @Published var openAIBase: String { didSet { defaults.set(openAIBase, forKey: "openAIBase") } }
    @Published var openAIModel: String { didSet { defaults.set(openAIModel, forKey: "openAIModel") } }
    @Published var anthropicBase: String { didSet { defaults.set(anthropicBase, forKey: "anthropicBase") } }
    @Published var anthropicModel: String { didSet { defaults.set(anthropicModel, forKey: "anthropicModel") } }
    @Published var geminiBase: String { didSet { defaults.set(geminiBase, forKey: "geminiBase") } }
    @Published var geminiModel: String { didSet { defaults.set(geminiModel, forKey: "geminiModel") } }

    @Published var automaticChatTitles: Bool {
        didSet { defaults.set(automaticChatTitles, forKey: "automaticChatTitles") }
    }

    @Published var speed: ResponseSpeed {
        didSet { defaults.set(speed.rawValue, forKey: "speed") }
    }
    @Published var temperature: Double {
        didSet { defaults.set(temperature, forKey: "temperature") }
    }
    @Published var keepAlive: String {
        didSet { defaults.set(keepAlive, forKey: "keepAlive") }
    }
    @Published var branchPrefix: String {
        didSet { defaults.set(branchPrefix, forKey: "branchPrefix") }
    }

    @Published private(set) var reasoningByModel: [String: String] = [:]
    @Published private(set) var contextWindowOverrides: [String: Int] = [:]
    @Published private(set) var visionOverrides: [String: Bool] = [:]
    @Published private(set) var inaccessibleKeys: Set<Provider> = []
    @Published private(set) var savedKeys: Set<Provider> = []
    @Published private(set) var isLoadingKeys = false
    private var credentials: [Provider: String] = [:] {
        didSet {
            if credentials[.openCode] != oldValue[.openCode] { openCodeRejected = false }
        }
    }
    @Published private(set) var openCodeRejected = false

    // Only invalidate the in-memory credential that actually received a 401.
    // The saved key remains available for explicit replacement or removal.
    func rejectOpenCodeKey(_ key: String) {
        guard credentials[.openCode] == key else { return }
        credentials[.openCode] = nil
        usingOpenCodeLogin = false
        openCodeRejected = true
    }
    @Published private(set) var usingOpenCodeLogin = false
    @Published private(set) var mcpServers: [MCPServerConfig] = []
    private(set) var managed: ManagedPolicy?

    var managedMCPLocked: Bool { managed?.mcpServers != nil }

    @Published var approvalPolicy: ApprovalPolicy {
        didSet {
            if let forced = managed?.approval {
                if approvalPolicy != forced { approvalPolicy = forced }
                return
            }
            defaults.set(approvalPolicy.rawValue, forKey: "approvalPolicy")
        }
    }
    @Published var sandboxMode: SandboxMode {
        didSet {
            if let forced = managed?.sandbox {
                if sandboxMode != forced { sandboxMode = forced }
                return
            }
            defaults.set(sandboxMode.rawValue, forKey: "sandboxMode")
        }
    }
    @Published var networkAccess: Bool {
        didSet {
            if let forced = managed?.network {
                if networkAccess != forced { networkAccess = forced }
                return
            }
            defaults.set(networkAccess, forKey: "networkAccess")
        }
    }
    @Published var workspacePath: String {
        didSet { defaults.set(workspacePath, forKey: "workspacePath") }
    }
    @Published var goalRoundLimit: Int {
        didSet { defaults.set(goalRoundLimit, forKey: "goalRoundLimit") }
    }
    @Published var maxToolSteps: Int {
        didSet {
            if let forced = managed?.maxToolSteps {
                let value = min(max(forced, 1), 24)
                if maxToolSteps != value { maxToolSteps = value }
                return
            }
            defaults.set(maxToolSteps, forKey: "maxToolSteps")
        }
    }
    @Published var autoCompact: Bool {
        didSet { defaults.set(autoCompact, forKey: "autoCompact") }
    }
    @Published var compactionThreshold: Double {
        didSet { defaults.set(compactionThreshold, forKey: "compactionThreshold") }
    }

    @Published var enableShell: Bool {
        didSet {
            if let forced = managed?.enableShell {
                if enableShell != forced { enableShell = forced }
                return
            }
            defaults.set(enableShell, forKey: "enableShell")
        }
    }
    @Published var enableFileEdits: Bool {
        didSet {
            if let forced = managed?.enableFileEdits {
                if enableFileEdits != forced { enableFileEdits = forced }
                return
            }
            defaults.set(enableFileEdits, forKey: "enableFileEdits")
        }
    }
    @Published var enableComputerUse: Bool {
        didSet {
            if let forced = managed?.enableComputerUse {
                if enableComputerUse != forced { enableComputerUse = forced }
                return
            }
            defaults.set(enableComputerUse, forKey: "enableComputerUse")
        }
    }
    @Published var enableWeb: Bool {
        didSet {
            if let forced = managed?.enableWeb {
                if enableWeb != forced { enableWeb = forced }
                return
            }
            defaults.set(enableWeb, forKey: "enableWeb")
        }
    }
    @Published var enableBrowser: Bool {
        didSet {
            if let forced = managed?.enableBrowser {
                if enableBrowser != forced { enableBrowser = forced }
                return
            }
            defaults.set(enableBrowser, forKey: "enableBrowser")
        }
    }
    @Published var enablePlan: Bool {
        didSet {
            if let forced = managed?.enablePlan {
                if enablePlan != forced { enablePlan = forced }
                return
            }
            defaults.set(enablePlan, forKey: "enablePlan")
        }
    }
    @Published var enableSemanticIndex: Bool {
        didSet { defaults.set(enableSemanticIndex, forKey: "enableSemanticIndex") }
    }
    @Published var enableLSP: Bool {
        didSet { defaults.set(enableLSP, forKey: "enableLSP") }
    }
    @Published var pluginCatalogURL: String {
        didSet { defaults.set(pluginCatalogURL, forKey: "pluginCatalogURL") }
    }
    @Published var pluginCatalogPublicKey: String {
        didSet { defaults.set(pluginCatalogPublicKey, forKey: "pluginCatalogPublicKey") }
    }

    @Published var browserCDPEndpoint: String {
        didSet { defaults.set(browserCDPEndpoint, forKey: "browserCDPEndpoint") }
    }

    @Published var autoReviewTools: Bool {
        didSet {
            if let forced = managed?.autoReview {
                if autoReviewTools != forced { autoReviewTools = forced }
                return
            }
            defaults.set(autoReviewTools, forKey: "autoReviewTools")
        }
    }


    @Published var customGesturesEnabled: Bool {
        didSet { defaults.set(customGesturesEnabled, forKey: "customGesturesEnabled") }
    }
    @Published var gesturesRequireOption: Bool {
        didSet { defaults.set(gesturesRequireOption, forKey: "gesturesRequireOption") }
    }
    @Published var gestureSwipeLeft: GestureAction {
        didSet { defaults.set(gestureSwipeLeft.rawValue, forKey: "gestureSwipeLeft") }
    }
    @Published var gestureSwipeRight: GestureAction {
        didSet { defaults.set(gestureSwipeRight.rawValue, forKey: "gestureSwipeRight") }
    }
    @Published var gestureSwipeUp: GestureAction {
        didSet { defaults.set(gestureSwipeUp.rawValue, forKey: "gestureSwipeUp") }
    }
    @Published var gestureSwipeDown: GestureAction {
        didSet { defaults.set(gestureSwipeDown.rawValue, forKey: "gestureSwipeDown") }
    }
    @Published var sidebarShowPreviews: Bool {
        didSet { defaults.set(sidebarShowPreviews, forKey: "sidebarShowPreviews") }
    }
    @Published var sidebarShowCounts: Bool {
        didSet { defaults.set(sidebarShowCounts, forKey: "sidebarShowCounts") }
    }
    @Published var transcriptFontSize: Double {
        didSet { defaults.set(transcriptFontSize, forKey: "transcriptFontSize") }
    }
    @Published var githubAPIBase: String {
        didSet { defaults.set(githubAPIBase, forKey: "githubAPIBase") }
    }
    @Published var exactProviderTokenCounting: Bool {
        didSet { defaults.set(exactProviderTokenCounting, forKey: "exactProviderTokenCounting") }
    }
    @Published var chronicleEnabled: Bool {
        didSet { defaults.set(chronicleEnabled, forKey: "chronicleEnabled") }
    }
    @Published var chronicleSuggestionsEnabled: Bool {
        didSet { defaults.set(chronicleSuggestionsEnabled, forKey: "chronicleSuggestionsEnabled") }
    }
    @Published var menuBarEnabled: Bool {
        didSet { defaults.set(menuBarEnabled, forKey: "menuBarEnabled") }
    }
    @Published var notifyOnFinish: Bool {
        didSet { defaults.set(notifyOnFinish, forKey: "notifyOnFinish") }
    }
    @Published var completionSound: Bool {
        didSet { defaults.set(completionSound, forKey: "completionSound") }
    }

    init(defaults: UserDefaults = .standard, credentials: CredentialAccess = .keychain) {
        self.defaults = defaults
        self.credentialAccess = credentials
        appearance = AppAppearance(rawValue: defaults.string(forKey: "appearance") ?? "system") ?? .system
        automaticChatTitles = defaults.object(forKey: "automaticChatTitles") as? Bool ?? true
        goalRoundLimit = RunCheckpoint.validatedLimit(defaults.integer(forKey: "goalRoundLimit"))
        localURL = defaults.string(forKey: "localURL") ?? Provider.local.defaultBaseURL
        let storedBase = defaults.string(forKey: "openCodeBase") ?? ""
        openCodeBase = ["", "https://opencode.ai/zen/go/v1", "https://opencode.ai/inference/go/v1"].contains(storedBase)
            ? Provider.openCode.defaultBaseURL : storedBase
        openCodeModel = defaults.string(forKey: "openCodeModel") ?? Provider.openCode.defaultModel
        openAIBase = defaults.string(forKey: "openAIBase") ?? Provider.openAI.defaultBaseURL
        openAIModel = defaults.string(forKey: "openAIModel") ?? Provider.openAI.defaultModel
        anthropicBase = defaults.string(forKey: "anthropicBase") ?? Provider.anthropic.defaultBaseURL
        anthropicModel = defaults.string(forKey: "anthropicModel") ?? Provider.anthropic.defaultModel
        geminiBase = defaults.string(forKey: "geminiBase") ?? Provider.gemini.defaultBaseURL
        geminiModel = defaults.string(forKey: "geminiModel") ?? Provider.gemini.defaultModel

        let storedTemperature = defaults.object(forKey: "temperature") as? Double ?? 0.7
        temperature = storedTemperature.isFinite ? min(max(storedTemperature, 0), 1.5) : 0.7
        speed = ResponseSpeed(rawValue: defaults.string(forKey: "speed") ?? "") ?? .balanced
        keepAlive = defaults.string(forKey: "keepAlive") ?? "30m"
        branchPrefix = defaults.string(forKey: "branchPrefix") ?? "talos/"

        approvalPolicy = ApprovalPolicy(rawValue: defaults.string(forKey: "approvalPolicy") ?? "") ?? .onRequest
        sandboxMode = SandboxMode(rawValue: defaults.string(forKey: "sandboxMode") ?? "") ?? .workspaceWrite
        networkAccess = defaults.bool(forKey: "networkAccess")
        let home = FileManager.default.homeDirectoryForCurrentUser
        let developer = home.appendingPathComponent("Developer")
        let fallback = FileManager.default.fileExists(atPath: developer.path) ? developer.path : home.path
        workspacePath = defaults.string(forKey: "workspacePath") ?? fallback
        let storedSteps = defaults.object(forKey: "maxToolSteps") as? Int ?? 8
        maxToolSteps = min(max(storedSteps, 1), 24)
        autoCompact = defaults.object(forKey: "autoCompact") as? Bool ?? true
        let storedThreshold = defaults.object(forKey: "compactionThreshold") as? Double ?? 0.8
        compactionThreshold = storedThreshold.isFinite ? min(max(storedThreshold, 0.5), 0.95) : 0.8

        enableShell = defaults.object(forKey: "enableShell") as? Bool ?? true
        enableFileEdits = defaults.object(forKey: "enableFileEdits") as? Bool ?? true
        enableComputerUse = defaults.object(forKey: "enableComputerUse") as? Bool ?? true
        enableWeb = defaults.object(forKey: "enableWeb") as? Bool ?? true
        enableBrowser = defaults.object(forKey: "enableBrowser") as? Bool ?? true
        enablePlan = defaults.object(forKey: "enablePlan") as? Bool ?? true
        enableLSP = defaults.object(forKey: "enableLSP") as? Bool ?? true
        enableSemanticIndex = defaults.object(forKey: "enableSemanticIndex") as? Bool ?? true
        pluginCatalogURL = defaults.string(forKey: "pluginCatalogURL") ?? ""
        pluginCatalogPublicKey = defaults.string(forKey: "pluginCatalogPublicKey") ?? ""
        browserCDPEndpoint = defaults.string(forKey: "browserCDPEndpoint") ?? "http://127.0.0.1:9222"
        autoReviewTools = defaults.object(forKey: "autoReviewTools") as? Bool ?? true


        customGesturesEnabled = defaults.bool(forKey: "customGesturesEnabled")
        gesturesRequireOption = defaults.object(forKey: "gesturesRequireOption") as? Bool ?? true
        gestureSwipeLeft = GestureAction(rawValue: defaults.string(forKey: "gestureSwipeLeft") ?? "") ?? .nextTask
        gestureSwipeRight = GestureAction(rawValue: defaults.string(forKey: "gestureSwipeRight") ?? "") ?? .previousTask
        gestureSwipeUp = GestureAction(rawValue: defaults.string(forKey: "gestureSwipeUp") ?? "") ?? .quickSwitcher
        gestureSwipeDown = GestureAction(rawValue: defaults.string(forKey: "gestureSwipeDown") ?? "") ?? .toggleInspector
        sidebarShowPreviews = defaults.object(forKey: "sidebarShowPreviews") as? Bool ?? false
        sidebarShowCounts = defaults.object(forKey: "sidebarShowCounts") as? Bool ?? false
        let storedFont = defaults.object(forKey: "transcriptFontSize") as? Double ?? 14
        transcriptFontSize = storedFont.isFinite ? min(max(storedFont, 12), 20) : 14
        githubAPIBase = defaults.string(forKey: "githubAPIBase") ?? "https://api.github.com"
        exactProviderTokenCounting = defaults.object(forKey: "exactProviderTokenCounting") as? Bool ?? true
        chronicleEnabled = defaults.bool(forKey: "chronicleEnabled")
        chronicleSuggestionsEnabled = defaults.bool(forKey: "chronicleSuggestionsEnabled")
        menuBarEnabled = defaults.object(forKey: "menuBarEnabled") as? Bool ?? true
        notifyOnFinish = defaults.bool(forKey: "notifyOnFinish")
        completionSound = defaults.object(forKey: "completionSound") as? Bool ?? true

        if let data = defaults.data(forKey: "reasoningByModel"),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            reasoningByModel = decoded
        }
        if let data = defaults.data(forKey: "contextWindowOverrides"),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
            contextWindowOverrides = decoded
        }
        if let data = defaults.data(forKey: "visionOverrides"),
           let decoded = try? JSONDecoder().decode([String: Bool].self, from: data) {
            visionOverrides = decoded
        }
        if let data = defaults.data(forKey: "mcpServers"),
           let decoded = try? JSONDecoder().decode([MCPServerConfig].self, from: data) {
            mcpServers = decoded
        }
    }

    func generation(reasoning: String?) -> GenerationSettings {
        GenerationSettings(
            temperature: temperature,
            maxTokens: speed.maxTokens,
            reasoning: reasoning,
            keepAlive: keepAlive
        )
    }

    func baseURL(for provider: Provider) -> String {
        switch provider {
        case .local: return localURL
        case .openCode: return openCodeBase
        case .openAI: return openAIBase
        case .anthropic: return anthropicBase
        case .gemini: return geminiBase
        }
    }

    func model(for provider: Provider) -> String {
        switch provider {
        case .local: return ""
        case .openCode: return openCodeModel
        case .openAI: return openAIModel
        case .anthropic: return anthropicModel
        case .gemini: return geminiModel
        }
    }

    func setModel(_ model: String, for provider: Provider) {
        switch provider {
        case .local: break
        case .openCode: openCodeModel = model
        case .openAI: openAIModel = model
        case .anthropic: anthropicModel = model
        case .gemini: geminiModel = model
        }
    }

    func reasoningValue(for choice: ModelChoice) -> String? {
        reasoningByModel[reasoningKey(for: choice)]
    }

    func setReasoning(_ value: String?, for choice: ModelChoice) {
        var next = reasoningByModel
        let key = reasoningKey(for: choice)
        if let value {
            next[key] = value
        } else {
            next.removeValue(forKey: key)
        }
        reasoningByModel = next
        if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: "reasoningByModel")
        }
    }

    func visionOverride(for choice: ModelChoice) -> Bool? {
        visionOverrides[reasoningKey(for: choice)]
    }

    func setVisionOverride(_ value: Bool?, for choice: ModelChoice) {
        var next = visionOverrides
        let key = reasoningKey(for: choice)
        if let value {
            next[key] = value
        } else {
            next.removeValue(forKey: key)
        }
        visionOverrides = next
        if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: "visionOverrides")
        }
    }

    func contextWindowOverride(for choice: ModelChoice) -> Int? {
        contextWindowOverrides[reasoningKey(for: choice)]
    }

    func setContextWindowOverride(_ value: Int?, for choice: ModelChoice) {
        var next = contextWindowOverrides
        let key = reasoningKey(for: choice)
        if let value, value > 0 {
            next[key] = value
        } else {
            next.removeValue(forKey: key)
        }
        contextWindowOverrides = next
        if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: "contextWindowOverrides")
        }
    }

    // Managed values are temporary overrides. Never write them to personal
    // defaults or leave an unlocked managed server behind when policy changes.
    private var personal = ManagedPolicy()

    func applyManagedPolicy(_ policy: ManagedPolicy) {
        var policy = policy
        if let steps = policy.maxToolSteps { policy.maxToolSteps = min(max(steps, 1), 24) }
        replacePolicy(policy)
    }

    func clearManagedPolicy() {
        replacePolicy(nil)
    }

    private func replacePolicy(_ policy: ManagedPolicy?) {
        managed = policy
        func update<Value: Equatable>(_ field: WritableKeyPath<ManagedPolicy, Value?>,
                                      _ setting: ReferenceWritableKeyPath<SettingsStore, Value>) {
            if let forced = policy?[keyPath: field] {
                if personal[keyPath: field] == nil { personal[keyPath: field] = self[keyPath: setting] }
                if self[keyPath: setting] != forced { self[keyPath: setting] = forced }
            } else if let previous = personal[keyPath: field] {
                personal[keyPath: field] = nil
                self[keyPath: setting] = previous
            }
        }
        update(\.approval, \.approvalPolicy)
        update(\.sandbox, \.sandboxMode)
        update(\.network, \.networkAccess)
        update(\.maxToolSteps, \.maxToolSteps)
        update(\.enableShell, \.enableShell)
        update(\.enableFileEdits, \.enableFileEdits)
        update(\.enableComputerUse, \.enableComputerUse)
        update(\.enableWeb, \.enableWeb)
        update(\.enableBrowser, \.enableBrowser)
        update(\.enablePlan, \.enablePlan)
        update(\.autoReview, \.autoReviewTools)
        update(\.mcpServers, \.mcpServers)
    }

    func addMCPServer(_ server: MCPServerConfig) {
        guard !managedMCPLocked else { return }
        mcpServers.append(server)
        saveMCP()
    }

    func importMCPServers(_ servers: [MCPServerConfig]) {
        guard !managedMCPLocked else { return }
        var names = Set(mcpServers.map(\.name))
        let additions = servers.filter { names.insert($0.name).inserted }
        guard !additions.isEmpty else { return }
        mcpServers.append(contentsOf: additions)
        saveMCP()
    }

    func removeMCPServer(_ server: MCPServerConfig) {
        guard !managedMCPLocked else { return }
        mcpServers.removeAll { $0.id == server.id }
        saveMCP()
    }

    func setMCPEnabled(_ server: MCPServerConfig, _ enabled: Bool) {
        guard !managedMCPLocked,
              let index = mcpServers.firstIndex(where: { $0.id == server.id }) else { return }
        mcpServers[index].enabled = enabled
        saveMCP()
    }

    private func saveMCP() {
        guard let data = try? JSONEncoder().encode(mcpServers) else { return }
        defaults.set(data, forKey: "mcpServers")
    }

    func key(for provider: Provider) -> String? {
        credentials[provider]
    }

    func saveKey(_ key: String, for provider: Provider) async throws {
        guard let account = provider.keyAccount else { return }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if savedKeys.contains(provider), credentials[provider] == trimmed { return }
        try await credentialAccess.save(trimmed, account)
        credentials[provider] = trimmed
        inaccessibleKeys.remove(provider)
        if provider == .openCode { usingOpenCodeLogin = false }
        savedKeys.insert(provider)
    }

    func clearKey(for provider: Provider) async throws {
        guard let account = provider.keyAccount else { return }
        try await credentialAccess.delete(account)
        credentials[provider] = nil
        if provider == .openCode {
            openCodeRejected = false
            usingOpenCodeLogin = false
        }
        inaccessibleKeys.remove(provider)
        savedKeys.remove(provider)
    }

    // Only the explicit provider action may initiate an interactive read.
    func loadSavedKey(for provider: Provider) async throws {
        guard let account = provider.keyAccount, !isLoadingKeys, credentials[provider] == nil else { return }
        isLoadingKeys = true
        defer { isLoadingKeys = false }
        do {
            let value = try await credentialAccess.read(account)
            guard !Task.isCancelled, credentials[provider] == nil else { return }
            inaccessibleKeys.remove(provider)
            if let value, !value.isEmpty {
                credentials[provider] = value
                savedKeys.insert(provider)
            }
        } catch {
            inaccessibleKeys.insert(provider)
            throw error
        }
    }

    // OpenCode already owns this credential. Never duplicate it in Keychain.
    func useOpenCodeLogin(_ key: String?) {
        credentials[.openCode] = key
        savedKeys.remove(.openCode)
        inaccessibleKeys.remove(.openCode)
        usingOpenCodeLogin = key != nil
    }

    func credentialStatus(for provider: Provider) -> String {
        if provider == .openCode && openCodeRejected { return String(localized: "Key rejected") }
        if provider == .openCode && usingOpenCodeLogin { return String(localized: "OpenCode login") }
        if inaccessibleKeys.contains(provider) { return String(localized: "Keychain unavailable") }
        return savedKeys.contains(provider) ? String(localized: "Key saved") : String(localized: "Not connected")
    }

    func resetGeneration() {
        speed = .balanced
        temperature = 0.7
        keepAlive = "30m"
        reasoningByModel = [:]
        defaults.removeObject(forKey: "reasoningByModel")
    }

    private func reasoningKey(for choice: ModelChoice) -> String {
        "\(choice.provider.rawValue)|\(choice.id)"
    }
}


enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: Self { self }
    var colorScheme: ColorScheme? {
        switch self { case .system: return nil; case .light: return .light; case .dark: return .dark }
    }
    var title: String {
        switch self { case .system: return String(localized: "System"); case .light: return String(localized: "Light"); case .dark: return String(localized: "Dark") }
    }
}
