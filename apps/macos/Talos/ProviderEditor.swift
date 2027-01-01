import SwiftUI
import AppKit

struct ProviderEditor: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    let provider: Provider

    @State private var checking: LocalModel?
    @State private var key = ""
    @State private var found: [String] = []
    @State private var busy = false
    @State private var notice: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: provider.symbol)
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.title)
                        .font(.title3.weight(.semibold))
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)

            Divider()

            Form {
                if provider == .local {
                    Section("Local server") {
                        TextField("Server", text: baseBinding)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Server")
                        HStack {
                            Text("\(model.localModels.count, specifier: "%lld") models available")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Refresh") {
                                Task { await model.refreshChoices() }
                            }
                        }
                        Text("Check exact replies, JSON and file calls with synthetic requests. No files are read.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(model.localModels) { local in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(local.name)
                                    if !local.detail.isEmpty {
                                        Text(local.detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if let check = model.localCheck(for: local.name) {
                                    let results = [check.exact, check.structured, check.fileCall]
                                        .map { $0 ? "✓" : "✗" }.joined(separator: "  ")
                                    let details = String(localized: "Exact reply · JSON · File call") + "\n" + results
                                    Text("\(check.score)/3")
                                        .monospacedDigit()
                                        .help(details)
                                        .accessibilityValue(Text(verbatim: details))
                                }
                                if checking == local {
                                    ProgressView().controlSize(.small)
                                    Button("Cancel") { checking = nil }
                                } else {
                                    Button("Check model") { checking = local }
                                        .disabled(checking != nil || model.hasActiveRuns)
                                }
                                if model.choice == ModelChoice(provider: .local, id: local.name) {
                                    Text("Selected")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Button("Use") {
                                        model.choose(ModelChoice(provider: .local, id: local.name))
                                    }
                                }
                            }
                        }
                    }
                } else {
                    Section("Credential") {
                        if provider == .openCode && settings.openCodeRejected {
                            Label(OpenCodeAuth.rejectedKeyMessage, systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .foregroundStyle(.orange)
                        }
                        HStack(spacing: 8) {
                            SecureField("API key", text: $key)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("API key")
                                .disabled(busy)
                            Button(LocalizedStringKey(settings.savedKeys.contains(provider) ? "Replace" : "Save")) {
                                Task { await saveKey() }
                            }
                            .disabled(busy || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if settings.savedKeys.contains(provider) {
                                Button("Remove", role: .destructive) {
                                    Task { await removeKey() }
                                }
                                .disabled(busy)
                            }
                        }
                        if settings.key(for: provider) == nil {
                            Button("Load saved key") { Task { await loadSavedKey() } }
                                .disabled(busy || settings.isLoadingKeys)
                        }
                        if provider == .openCode {
                            if settings.usingOpenCodeLogin {
                                Button("Disconnect OpenCode") {
                                    settings.useOpenCodeLogin(nil)
                                    notice = nil
                                    Task { await model.refreshChoices() }
                                }
                                .disabled(busy)
                            } else {
                                Button("Use OpenCode login") { Task { await importOpenCode() } }
                                    .disabled(busy || settings.isLoadingKeys)
                                Text("Uses your local OpenCode login for this session without saving another key.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let apiKeyURL = provider.apiKeyURL {
                            Link("Get an API key", destination: apiKeyURL)
                                .font(.caption)
                        }
                    }

                    Section("Endpoint") {
                        TextField("Base URL", text: baseBinding)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Base URL")
                        TextField("Model", text: modelBinding)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Model")
                            .onSubmit {
                                if model.choice.provider == provider {
                                    model.choose(ModelChoice(provider: provider, id: settings.model(for: provider)))
                                }
                                Task { await model.refreshChoices() }
                            }
                        HStack {
                            Button("Discover Models") { Task { await discover() } }
                                .disabled(settings.key(for: provider) == nil || busy)
                            if busy {
                                ProgressView().controlSize(.small)
                            }
                            Spacer()
                        }
                    }

                    if !found.isEmpty && !(provider == .openCode && settings.openCodeRejected) {
                        Section("Found models") {
                            ForEach(found, id: \.self) { id in
                                Button {
                                    settings.setModel(id, for: provider)
                                    if model.choice.provider == provider {
                                        model.choose(ModelChoice(provider: provider, id: id))
                                    }
                                    notice = String(localized: "Using \(id)")
                                    Task { await model.refreshChoices() }
                                } label: {
                                    HStack {
                                        Text(id)
                                            .lineLimit(1)
                                        Spacer()
                                        if id == settings.model(for: provider) {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if let notice, !(provider == .openCode && settings.openCodeRejected) {
                    Section {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Text(provider.providerNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 600, height: 580)
        .onChange(of: settings.baseURL(for: provider)) {
            found = []
            notice = nil
        }
        .task(id: checking) {
            guard let entry = checking else { return }
            notice = nil
            defer { if !Task.isCancelled, checking == entry { checking = nil } }
            do {
                try await model.checkLocalModel(entry)
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { notice = error.localizedDescription }
            }
        }
        .onChange(of: settings.localURL) { checking = nil }
        .onChange(of: settings.key(for: provider)) {
            // A discovered list belongs to one account at one endpoint.
            found = []
        }
    }

    private var status: String {
        if provider == .local {
            return model.localModels.isEmpty ? "Server offline" : "\(model.localModels.count) models"
        }
        return settings.credentialStatus(for: provider)
    }

    private var baseBinding: Binding<String> {
        Binding(
            get: { settings.baseURL(for: provider) },
            set: { value in
                switch provider {
                case .local: settings.localURL = value
                case .openCode: settings.openCodeBase = value
                case .openAI: settings.openAIBase = value
                case .anthropic: settings.anthropicBase = value
                case .gemini: settings.geminiBase = value
                }
            }
        )
    }

    private var modelBinding: Binding<String> {
        Binding(
            get: { settings.model(for: provider) },
            set: { settings.setModel($0, for: provider) }
        )
    }

    private func saveKey() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await settings.saveKey(key, for: provider)
            key = ""
            notice = String(localized: "\(provider.title) key saved in Keychain.")
            Task { await model.refreshChoices() }
        } catch {
            notice = String(localized: "Could not save the \(provider.title) key.")
        }
    }

    private func loadSavedKey() async {
        guard !busy else { return }
        let previous = model.choice
        busy = true
        defer { busy = false }
        do {
            try await settings.loadSavedKey(for: provider)
            guard settings.key(for: provider) != nil else {
                notice = String(localized: "No saved key found for this provider.")
                return
            }
            notice = nil
            await selectAvailableModel(ifUnchanged: previous)
        } catch {
            notice = String(localized: "Keychain unavailable")
        }
    }

    private func selectAvailableModel(ifUnchanged previous: ModelChoice) async {
        let target = ModelChoice(provider: provider, id: settings.model(for: provider))
        await model.refreshChoices()
        guard model.choice == previous, model.choices.contains(target),
              settings.model(for: provider) == target.id, settings.key(for: provider) != nil else { return }
        model.choose(target)
    }

    private func importOpenCode() async {
        guard !busy else { return }
        let previous = model.choice
        busy = true
        defer { busy = false }
        do {
            let imported = try await Task.detached { try OpenCodeAuth.readKey() }.value
            settings.useOpenCodeLogin(imported)
            notice = nil
            await selectAvailableModel(ifUnchanged: previous)
        } catch {
            notice = error.localizedDescription
        }
    }

    private func removeKey() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await settings.clearKey(for: provider)
            notice = String(localized: "\(provider.title) key removed.")
            await model.refreshChoices()
        } catch {
            notice = String(localized: "Could not remove the \(provider.title) key.")
        }
    }

    @MainActor
    private func discover() async {
        guard let key = settings.key(for: provider) else {
            notice = String(localized: "Add an API key first.")
            return
        }
        let endpoint = settings.baseURL(for: provider)
        busy = true
        found = []
        defer { busy = false }
        do {
            let ids: [String]
            switch provider {
            case .openCode:
                ids = try await OpenCodeCatalog.fetch(token: key)
                    .filter(\.isRouted)
                    .map(\.id)
            case .openAI:
                ids = try await OpenAICompatibleClient(baseURL: endpoint, apiKey: key).models()
            case .anthropic:
                ids = try await AnthropicClient(baseURL: endpoint, apiKey: key).models()
            case .gemini:
                ids = try await OpenAICompatibleClient(baseURL: endpoint, apiKey: key).models()
            case .local:
                return
            }
            guard settings.key(for: provider) == key, settings.baseURL(for: provider) == endpoint else { return }
            found = Set(ids.filter { !$0.isEmpty }).sorted()
            notice = String(localized: "\(found.count) models found")
        } catch OpenCodeAuthError.rejectedKey {
            model.rejectOpenCodeKey(key)
            found = []
        } catch {
            guard settings.key(for: provider) == key, settings.baseURL(for: provider) == endpoint else { return }
            notice = error.localizedDescription
        }
    }
}
