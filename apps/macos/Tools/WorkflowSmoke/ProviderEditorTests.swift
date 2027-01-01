@testable import Talos
import SwiftUI

/// Synthetic credentials only. The callback models a choice made while the
/// credential prompt is pending, without relying on a timer or a real prompt.
private actor EditorCredentials {
    var stored: [String: String] = [:]
    private var onRead: (@MainActor @Sendable () -> Void)?

    func beforeNextRead(_ action: @escaping @MainActor @Sendable () -> Void) {
        onRead = action
    }

    func read(_ account: String) async throws -> String? {
        if account == Provider.anthropic.keyAccount { throw CocoaError(.fileReadNoPermission) }
        let action = onRead
        onRead = nil
        await action?()
        return stored[account]
    }

    func save(_ value: String, _ account: String) throws {
        if value == "unavailable" { throw CocoaError(.fileWriteNoPermission) }
        stored[account] = value
    }

    func delete(_ account: String) throws {
        if account == Provider.gemini.keyAccount { throw CocoaError(.fileWriteNoPermission) }
        stored.removeValue(forKey: account)
    }
}

extension WindowProbe {
    func providerWorkflows() async throws {
        // Keep AppKit from grouping the two probes behind a tab bar.
        window.orderOut(nil)
        defer { window.orderBack(nil) }
        let keys = EditorCredentials()
        let fixture = AppModel(credentials: .init(
            read: { try await keys.read($0) },
            save: { try await keys.save($0, $1) },
            delete: { try await keys.delete($0) }
        ))
        let endpoint = "http://127.0.0.1:" + CommandLine.arguments[2]
        guard fixture.settings.localURL == endpoint else { throw Failure("Unexpected local provider") }
        fixture.settings.exactProviderTokenCounting = false
        let ui = WindowProbe(fixture)
        defer { ui.window.close() }
        try await ui.localAndSessionProviders()
        try await ui.hostedProviderEditors(keys, endpoint: endpoint)
        print("PASS provider selection, credential changes, model discovery and stale selection protection")
    }

    private func editField(_ label: String, _ value: String) async throws {
        let field = try await expect(label, role: "AXTextField", enabled: true).element
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, value as CFString) == .success ||
              AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, value as CFString) == .success
        else { throw Failure("Unable to edit \(label)") }
        try await settle()
    }

    private func localAndSessionProviders() async throws {
        let settings = model.settings
        // Let startup finish discovery before installing the fake session.
        // Disconnect it before any later refresh can request an external catalog.
        try await wait("initial local catalog") { model.localModels.map(\.name) == ["fixture:2b"] }
        settings.useOpenCodeLogin("fixture-expired")
        model.rejectOpenCodeKey("fixture-expired")
        try await show(ProviderEditor(provider: .openCode))
        _ = try await expect("Key rejected")
        try await editField("Base URL", settings.localURL)
        guard settings.openCodeBase == settings.localURL else { throw Failure("OpenCode endpoint editing") }
        settings.useOpenCodeLogin("fixture-session")
        _ = try await expect("OpenCode login")
        try await press("Disconnect OpenCode")
        _ = try await expect("Use OpenCode login")
        guard !settings.usingOpenCodeLogin, settings.key(for: .openCode) == nil else {
            throw Failure("OpenCode session retained after disconnect")
        }
        await model.refreshChoices()
        model.choose(ModelChoice(provider: .local, id: "previous"))
        model.localModels = []
        try await show(ProviderEditor(provider: .local))
        _ = try await expect("Server offline")
        let endpoint = settings.localURL
        try await editField("Server", endpoint + "/")
        guard settings.localURL == endpoint + "/" else { throw Failure("Local endpoint editing") }
        try await editField("Server", endpoint)
        guard settings.localURL == endpoint else { throw Failure("Local endpoint restoration") }
        try await press("Refresh")
        try await press("Check model")
        try await wait("Local model diagnostics") { model.localCheck(for: "fixture:2b")?.score == 3 }
        try await press("Use")
        _ = try await expect("Selected")
        guard model.choice == ModelChoice(provider: .local, id: "fixture:2b") else {
            throw Failure("Local model selection")
        }
    }

    private func hostedProviderEditors(_ keys: EditorCredentials, endpoint: String) async throws {
        let settings = model.settings
        let local = model.choice
        guard let account = Provider.openAI.keyAccount else { throw Failure("Missing OpenAI account") }
        try await keys.save("fixture-initial", account)
        try await show(ProviderEditor(provider: .openAI))
        let discover = try await expect("Discover Models", role: "AXButton")
        guard !discover.enabled else {
            throw Failure("Discovery enabled without a key")
        }
        try await editField("Base URL", endpoint + "/v1")
        try await editField("Model", "fixture-manual")
        guard settings.openAIBase == endpoint + "/v1", settings.openAIModel == "fixture-manual" else {
            throw Failure("Provider endpoint or model editing failed")
        }
        try await press("Load saved key")
        try await wait("loaded provider selection") {
            model.choice == ModelChoice(provider: .openAI, id: "fixture-manual")
        }
        try await discoverFixture()
        try await press("fixture-b")
        guard settings.openAIModel == "fixture-b", model.choice == ModelChoice(provider: .openAI, id: "fixture-b") else {
            throw Failure("Selecting a discovered model did not update the active provider")
        }

        try await editField("API key", "fixture-replacement")
        try await press("Replace")
        _ = try await expect("OpenAI key saved in Keychain.")
        guard settings.key(for: .openAI) == "fixture-replacement",
              await keys.stored[account] == "fixture-replacement" else { throw Failure("Key replacement") }
        try await expectNoCatalog()
        try await discoverFixture()
        try await press("Remove")
        _ = try await expect("OpenAI key removed.")
        guard settings.key(for: .openAI) == nil, await keys.stored[account] == nil else {
            throw Failure("Key removal")
        }
        try await expectNoCatalog()

        try await keys.save("fixture-restored", account)
        await keys.beforeNextRead { [model] in model.choose(local) }
        try await press("Load saved key")
        try await wait("restored provider catalog") {
            model.choices.contains(ModelChoice(provider: .openAI, id: "fixture-b"))
        }
        try await settle()
        guard model.choice == local else { throw Failure("A pending key load overrode the newer model selection") }

        try await show(ProviderEditor(provider: .anthropic))
        try await editField("Base URL", endpoint)
        guard settings.anthropicBase == endpoint else { throw Failure("Wrong Anthropic endpoint") }
        try await press("Load saved key")
        _ = try await expect("Keychain unavailable")
        try await editField("API key", "unavailable")
        try await press("Save")
        _ = try await expect("Could not save the Anthropic key.")
        guard settings.key(for: .anthropic) == nil else { throw Failure("Failed save activated key") }
        try await editField("API key", "fixture-anthropic")
        try await press("Save")
        _ = try await expect("Anthropic key saved in Keychain.")
        try await discoverFixture()
        try await press("fixture-a")
        guard settings.anthropicModel == "fixture-a", model.choice == local else {
            throw Failure("Configuring a different provider changed the active model")
        }
        try await editField("Base URL", endpoint + "/missing")
        guard settings.anthropicBase == endpoint + "/missing" else { throw Failure("Wrong edited endpoint") }
        try await expectNoCatalog()
        try await press("Discover Models")
        _ = try await expect("Anthropic answered 404. Check the API key.")

        try await show(ProviderEditor(provider: .gemini))
        try await editField("Base URL", endpoint + "/v1")
        guard settings.geminiBase == endpoint + "/v1" else { throw Failure("Wrong Gemini endpoint") }
        try await press("Load saved key")
        _ = try await expect("No saved key found for this provider.")
        try await editField("API key", "fixture-gemini")
        try await press("Save")
        try await discoverFixture()
        try await press("Remove")
        _ = try await expect("Could not remove the Google Gemini key.")
        guard settings.key(for: .gemini) == "fixture-gemini" else { throw Failure("Failed removal cleared the key") }
        _ = try await expect("fixture-b", role: "AXButton")
    }

    private func discoverFixture() async throws {
        try await press("Discover Models")
        _ = try await expect("Found models")
        let names = controls().filter { $0.role == "AXButton" }.compactMap { control in
            control.text.first { ["fixture-a", "fixture-b"].contains($0) }
        }
        guard names == ["fixture-a", "fixture-b"] else { throw Failure("Expected two unique catalog rows, got \(names)") }
    }

    private func expectNoCatalog() async throws {
        try await wait("old catalog to disappear") {
            !controls().contains { $0.text.contains("Found models") }
        }
    }
}
