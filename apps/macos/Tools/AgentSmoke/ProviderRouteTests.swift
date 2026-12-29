@testable import Talos
import Foundation

/// Send complete AppModel turns to loopback and check the route actually hit.
@MainActor
func checkProviderRoutes(endpoint: String) async throws {
    let model = AppModel(credentials: .init(read: { _ in nil }, save: { _, _ in }, delete: { _ in }))
    let initialDeadline = ContinuousClock.now + .seconds(5)
    while model.localModels.isEmpty && ContinuousClock.now < initialDeadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    guard !model.localModels.isEmpty else { throw AgentSmoke.Failure("Initial discovery did not finish") }
    let settings = model.settings
    settings.exactProviderTokenCounting = false
    settings.openAIBase = endpoint + "/openAI/v1"
    settings.anthropicBase = endpoint + "/anthropic"
    settings.geminiBase = endpoint + "/gemini/v1"
    settings.openCodeBase = endpoint + "/openCode/v1"

    func send(_ choice: ModelChoice, route: String) async throws {
        model.newSession()
        model.choose(choice)
        guard let id = model.selectedID, model.choices.contains(choice) else {
            throw AgentSmoke.Failure("Missing model \(choice.id) after refresh")
        }
        _ = try model.startRun(sessionID: id, text: "Identify the route").get()
        let deadline = ContinuousClock.now + .seconds(8)
        while model.hasActiveRuns && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let last = model.selected?.messages.last
        guard !model.hasActiveRuns, last?.role == .assistant, last?.isStreaming == false,
              last?.text == choice.provider.rawValue + " via " + route,
              let usage = model.usage.records.last, usage.sessionID == id, usage.total > 0,
              usage.model == choice.id, usage.provider == choice.provider else {
            throw AgentSmoke.Failure("Wrong reply or usage for \(choice.id) via \(route)")
        }
    }

    let direct: [Provider] = [.openAI, .gemini, .anthropic]
    for provider in direct {
        try await settings.saveKey("fixture-" + provider.rawValue, for: provider)
        settings.setModel("fixture-" + provider.rawValue, for: provider)
    }
    await model.refreshChoices()
    for provider in direct {
        try await send(ModelChoice(provider: provider, id: settings.model(for: provider)),
                       route: provider == .anthropic ? "messages" : "chat/completions")
    }
    // Supply the catalog locally. Never fetch from the hosted discovery service.
    settings.useOpenCodeLogin("fixture-openCode")
    let base = settings.openCodeBase
    for api in ["messages", "responses", "chat-completions"] {
        let choice = ModelChoice(provider: .openCode, id: "fixture-" + api)
        model.openCodeModels = [OpenCodeModel(id: choice.id, name: choice.id, recommendedAPI: api,
                                              inputModalities: [], reasoningEfforts: [], contextLimit: 4096,
                                              chatBaseURL: base, responsesBaseURL: base, messagesBaseURL: base)]
        model.choices.append(choice)
        try await send(choice, route: api == "chat-completions" ? "chat/completions" : api)
    }
    print("PASS direct and OpenCode routes, streamed replies, session headers and usage across six turns")
}
