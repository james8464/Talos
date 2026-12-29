import SwiftUI
import AppKit
import AVFoundation
import Speech
import Charts
import UniformTypeIdentifiers
import CoreImage
import CoreImage.CIFilterBuiltins

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var query = ""

    private var filteredSections: [SettingsSection] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return SettingsSection.allCases }
        return SettingsSection.allCases.filter { section in
            section.title.localizedCaseInsensitiveContains(trimmed)
                || section.keywords.contains { $0.localizedCaseInsensitiveContains(trimmed) }
        }
    }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(
                get: { model.settingsSection },
                set: { section in
                    guard section != model.settingsSection else { return }
                    // Native List can invoke its setter during a view update.
                    DispatchQueue.main.async { model.settingsSection = section }
                }
            )) {
                ForEach(SettingsCategory.allCases) { category in
                    let sections = filteredSections.filter { $0.category == category }
                    if !sections.isEmpty {
                        Section(category.title) {
                            ForEach(sections) { section in
                                Label(section.title, systemImage: section.symbol)
                                    .tag(section)
                                    .padding(.vertical, 2)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $query, placement: .sidebar, prompt: "Search Settings")
            .overlay {
                if filteredSections.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 230)
            .onChange(of: query) {
                guard !filteredSections.isEmpty,
                      !filteredSections.contains(model.settingsSection),
                      let first = filteredSections.first else { return }
                model.settingsSection = first
            }
        } detail: {
            detail
                .navigationTitle(model.settingsSection.title)
        }
        .frame(minWidth: 760, idealWidth: 880, minHeight: 560, idealHeight: 660)
    }

    @ViewBuilder
    private var detail: some View {
        switch model.settingsSection {
        case .general:
            GeneralSettingsView()
        case .projects:
            ProjectsSettingsView()
        case .models:
            ModelsSettingsView()
        case .providers:
            ProvidersSettingsView()
        case .tools:
            ToolsSettingsView()
        case .profiles:
            ProfilesSettingsView()
        case .hooks:
            HooksSettingsView()
        case .memory:
            MemorySettingsView()
        case .chronicle:
            ChronicleSettingsView()
        case .policy:
            ManagedPolicySettingsView()
        case .skills:
            SkillsSettingsView()
        case .plugins:
            PluginsSettingsView()
        case .mcp:
            MCPSettingsView()
        case .remote:
            RemoteSettingsView()
        case .appearance:
            AppearanceSettingsView()
        case .usage:
            UsageSettingsView()
        case .advanced:
            AdvancedSettingsView()
        case .about:
            AboutSettingsView()
        }
    }
}

private enum SettingsCategory: String, CaseIterable, Identifiable {
    case app, workspace, connections, system

    var id: Self { self }

    var title: String {
        switch self {
        case .app: return String(localized: "App")
        case .workspace: return String(localized: "Workspace")
        case .connections: return String(localized: "Connections")
        case .system: return String(localized: "System")
        }
    }
}

enum SettingsSection: String, CaseIterable, Identifiable {
    case general
    case projects
    case models
    case providers
    case tools
    case profiles
    case hooks
    case memory
    case chronicle
    case policy
    case skills
    case plugins
    case mcp
    case remote
    case appearance
    case usage
    case advanced
    case about

    var id: String { rawValue }

    fileprivate var category: SettingsCategory {
        switch self {
        case .general, .appearance, .profiles: return .app
        case .projects, .tools, .skills, .hooks, .memory, .chronicle: return .workspace
        case .models, .providers, .plugins, .mcp, .remote: return .connections
        case .policy, .usage, .advanced, .about: return .system
        }
    }

    var keywords: [String] {
        switch self {
        case .general:
            return ["appearance", "theme", "dark", "light", "model", "speed", "inspector", "menu bar", "window"]
        case .projects:
            return ["folder", "workspace", "path", "recent", "project"]
        case .models:
            return ["model", "context", "reasoning", "vision", "capabilities", "token"]
        case .providers:
            return ["key", "keychain", "api", "openai", "anthropic", "gemini", "google", "ollama", "opencode", "provider", "login"]
        case .tools:
            return ["shell", "terminal", "files", "computer", "browser", "web", "plan", "lsp", "language server", "semantic", "search", "approvals", "sandbox", "network", "embeddings"]
        case .profiles:
            return ["profile", "switch", "configuration", "preset"]
        case .hooks:
            return ["hook", "script", "event", "trust", "automation"]
        case .memory:
            return ["memory", "goal", "remember", "context"]
        case .chronicle:
            return ["history", "suggestions", "ambient", "chronicle", "activity"]
        case .policy:
            return ["managed", "mdm", "signed", "policy", "lock", "enterprise"]
        case .skills:
            return ["skill", "skills", "skill.md", "instructions"]
        case .plugins:
            return ["plugin", "catalog", "marketplace", "signature", "extension"]
        case .mcp:
            return ["mcp", "tools", "resources", "oauth", "servers", "model context protocol"]
        case .remote:
            return ["phone", "remote", "qr", "daemon", "mobile"]
        case .appearance:
            return ["font", "transcript", "text size", "messages", "notifications", "sound", "gestures", "trackpad", "swipe"]
        case .usage:
            return ["tokens", "cost", "usage", "audit", "export", "context", "history"]
        case .advanced:
            return ["compaction", "context", "updates", "debug", "experimental"]
        case .about:
            return ["version", "license", "credits", "about", "links"]
        }
    }

    var title: String {
        switch self {
        case .general: return String(localized: "General")
        case .projects: return String(localized: "Projects")
        case .models: return String(localized: "Models")
        case .providers: return String(localized: "Providers")
        case .tools: return String(localized: "Tools")
        case .profiles: return String(localized: "Profiles")
        case .hooks: return String(localized: "Hooks")
        case .memory: return String(localized: "Memory")
        case .chronicle: return String(localized: "Chronicle")
        case .policy: return String(localized: "Policy")
        case .skills: return String(localized: "Skills")
        case .plugins: return String(localized: "Plugins")
        case .mcp: return "MCP"
        case .remote: return String(localized: "Remote")
        case .appearance: return String(localized: "Appearance")
        case .usage: return String(localized: "Usage")
        case .advanced: return String(localized: "Advanced")
        case .about: return String(localized: "About")
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .projects: return "folder"
        case .models: return "cpu"
        case .providers: return "key"
        case .tools: return "wrench.and.screwdriver"
        case .profiles: return "person.crop.rectangle.stack"
        case .hooks: return "bolt.badge.clock"
        case .memory: return "brain"
        case .chronicle: return "clock.arrow.circlepath"
        case .policy: return "checkmark.shield"
        case .skills: return "sparkles"
        case .plugins: return "puzzlepiece.extension"
        case .mcp: return "point.3.connected.trianglepath.dotted"
        case .remote: return "iphone"
        case .appearance: return "paintbrush"
        case .usage: return "chart.bar.xaxis"
        case .advanced: return "slider.horizontal.3"
        case .about: return "info.circle"
        }
    }
}

private struct GeneralSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        Form {
            Section("Model") {
                Picker("Active model", selection: Binding(
                    get: { model.choice },
                    set: { model.choose($0) }
                )) {
                    ForEach(model.pickerChoices) { choice in
                        Text(choice.display).tag(choice)
                    }
                }
                .accessibilityLabel("Active model")
                .disabled(model.choices.isEmpty || model.managedPolicy?.isModelLocked == true)
                if model.managedPolicy?.isModelLocked == true {
                    Text("The model is fixed by the managed policy.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text(model.status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") {
                        Task { await model.refreshChoices() }
                    }
                }

                if model.choices.isEmpty {
                    Text("Start Ollama or add a provider key in Providers.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Reasoning") {
                if model.modelCapabilities.reasoningOptions.isEmpty {
                    Text(model.modelCapabilities.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Reasoning", selection: Binding(
                        get: { model.reasoningSelection ?? model.modelCapabilities.reasoningOptions.first?.id ?? "" },
                        set: { model.setReasoning($0) }
                    )) {
                        ForEach(model.modelCapabilities.reasoningOptions) { option in
                            Text(option.title).tag(option.id)
                        }
                    }
                    .accessibilityLabel("Reasoning effort")
                    .disabled(model.managedPolicy?.isReasoningLocked == true)
                    Text(selectedDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Response") {
                Picker("Speed", selection: $settings.speed) {
                    ForEach(ResponseSpeed.allCases) { speed in
                        Text(speed.title).tag(speed)
                    }
                }
                .accessibilityLabel("Response speed")
                Text(settings.speed.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent("Output budget") {
                    Text("\(settings.speed.maxTokens) tokens")
                }
            }

            Section("Chats") {
                Toggle("Use local AI for chat titles", isOn: $settings.automaticChatTitles)
                    .accessibilityLabel("Use local AI for chat titles")
                Text("Titles are created on this Mac. If local AI is unavailable, a short title is taken from your message. Renaming a chat always keeps your chosen title.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Window") {
                Toggle("Show details inspector", isOn: $model.showInspector)
                    .accessibilityLabel("Show details inspector")
                Toggle("Show Talos in the menu bar", isOn: $settings.menuBarEnabled)
                    .accessibilityLabel("Show Talos in the menu bar")
            }

            Section {
                Text("Shell, file, web, plan, and computer tools are available with every model. Configure them in Tools.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var selectedDetail: String {
        model.modelCapabilities.reasoningOptions
            .first(where: { $0.id == model.reasoningSelection })?
            .detail ?? model.modelCapabilities.summary
    }
}

private struct ModelsSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @State private var editingProvider: Provider?

    var body: some View {
        Form {
            Section("Selected model") {
                LabeledContent("Model", value: model.choice.display)
                LabeledContent("Reasoning", value: model.reasoningTitle)
                LabeledContent("Vision") {
                    Text(LocalizedStringKey(model.modelCapabilities.supportsVision ? "Images" : "Text only"))
                }
                Toggle("Use provider token counters", isOn: $settings.exactProviderTokenCounting)
                    .accessibilityLabel("Use provider token counters")
                    .onChange(of: settings.exactProviderTokenCounting) {
                        Task { await model.refreshCapabilities() }
                    }
                Text("Use exact context counts when the selected provider supports them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Vision override", selection: Binding(
                    get: { settings.visionOverride(for: model.choice) },
                    set: { value in
                        settings.setVisionOverride(value, for: model.choice)
                        Task { await model.refreshCapabilities() }
                    }
                )) {
                    Text("Automatic").tag(Optional<Bool>.none)
                    Text("Send images and PDF pages").tag(Optional<Bool>.some(true))
                    Text("Text only").tag(Optional<Bool>.some(false))
                }
                .accessibilityLabel("Vision override")
                Text("Use this for uncatalogued vision models whose metadata does not report image support.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent("Context window", value: model.contextLimit.map { $0.formatted() } ?? String(localized: "Unknown"))
                LabeledContent("Context used", value: model.contextUsage.label)
                Text(model.modelCapabilities.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Context window override", text: contextOverrideBinding)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Context window override")
                    .onSubmit { Task { await model.refreshCapabilities() } }
            }

            Section("Local") {
                TextField("Server", text: $settings.localURL)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Server")
                HStack {
                    Text(String(localized: "\(model.localModels.count) models found"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") {
                        Task { await model.refreshChoices() }
                    }
                }
                ForEach(model.localModels) { local in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(local.name)
                            if !local.detail.isEmpty {
                                Text(local.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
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
                if model.localModels.isEmpty {
                    Text("No local models found. Start Ollama, then refresh.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Cloud models") {
                ForEach(Provider.allCases) { provider in
                    if provider != .local {
                    HStack(spacing: 10) {
                        Image(systemName: provider.symbol)
                            .frame(width: 18)
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(provider.title)
                            Text(settings.model(for: provider))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(settings.credentialStatus(for: provider))
                            .font(.caption)
                            .foregroundStyle(settings.key(for: provider) != nil ? Color.secondary : Color.orange)
                        Button("Configure…") {
                            editingProvider = provider
                        }
                        .buttonStyle(.borderless)
                    }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .sheet(item: $editingProvider) { provider in
            ProviderEditor(provider: provider)
                .environmentObject(model)
                .environmentObject(settings)
        }
    }

    private var contextOverrideBinding: Binding<String> {
        Binding(
            get: {
                settings.contextWindowOverride(for: model.choice).map(String.init) ?? ""
            },
            set: { value in
                settings.setContextWindowOverride(Int(value.trimmingCharacters(in: .whitespaces)), for: model.choice)
            }
        )
    }
}

private struct ProvidersSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @State private var editingProvider: Provider?

    var body: some View {
        Form {
            Section("Cloud") {
                ForEach(Provider.allCases) { provider in
                    if provider != .local {
                        ProviderSettingsRow(provider: provider) {
                            editingProvider = provider
                        }
                    }
                }
            }

            Section("Local") {
                ProviderSettingsRow(provider: .local) {
                    editingProvider = .local
                }
            }

            Section("Subscriptions") {
                Text("ChatGPT Plus and Claude Pro subscriptions do not include API access for third-party apps. OpenCode Go can be imported from the local OpenCode login. Other hosted providers use API keys.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .sheet(item: $editingProvider) { provider in
            ProviderEditor(provider: provider)
                .environmentObject(model)
                .environmentObject(settings)
        }
    }
}

private struct ProviderSettingsRow: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    let provider: Provider
    var onConfigure: () -> Void

    var body: some View {
        Button {
            onConfigure()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: provider.symbol)
                    .frame(width: 18)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.title)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var subtitle: String {
        if provider == .local {
            return model.localModels.isEmpty
                ? String(localized: "Ollama · offline")
                : String(localized: "Ollama · \(model.localModels.count) models")
        }
        return "\(settings.model(for: provider)) · \(settings.baseURL(for: provider))"
    }

    private var status: String {
        if provider == .local {
            return model.localModels.isEmpty ? String(localized: "Offline") : String(localized: "Ready")
        }
        return settings.credentialStatus(for: provider)
    }
}

private struct ProjectsSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        Form {
            Section("Current project") {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.currentProject?.name ?? String(localized: "Project"))
                            .font(.headline)
                        Text(model.projectURL.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button("Browse Files…") { model.showProjectBrowser = true }
                }
                HStack {
                    Button("Open Folder…") { model.chooseProject() }
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([model.projectURL])
                    }
                }
                Text("The project folder is the workspace for shell, file, search, and document tools.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Recent projects") {
                if model.projects.projects.isEmpty {
                    Text("No projects yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.projects.sorted) { project in
                        HStack(spacing: 10) {
                            Button {
                                model.openProject(project)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(project.name)
                                    Text(project.path)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Spacer()
                            if project.path == model.currentProject?.path {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.secondary)
                            }
                            Button(role: .destructive) {
                                model.projects.remove(project)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            Section("Workspace") {
                LabeledContent("Path") {
                    Text(settings.workspacePath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Button("Sync Workspace to Current Project") {
                    settings.workspacePath = model.projectURL.path
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

private struct ToolsSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @State private var accessibility = ToolPermission.accessibility
    @State private var bridgeResult: String?
    @State private var screenRecording = ToolPermission.screenRecording
    @State private var microphone = DictationController.currentPermissions().microphone
    @State private var speech = DictationController.currentPermissions().speech

    var body: some View {
        Form {
            Section("Approvals and sandbox") {
                Picker("Approval policy", selection: $settings.approvalPolicy) {
                    ForEach(ApprovalPolicy.allCases) { policy in
                        Text(policy.title).tag(policy)
                    }
                }
                .accessibilityLabel("Approval policy")
                .disabled(settings.managed?.approval != nil)
                Text(settings.approvalPolicy.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Sandbox", selection: $settings.sandboxMode) {
                    ForEach(SandboxMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .accessibilityLabel("Sandbox")
                .disabled(settings.managed?.sandbox != nil)
                Text(settings.sandboxMode.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Allow network access for shell commands and web tools", isOn: $settings.networkAccess)
                    .accessibilityLabel("Allow network access for shell commands and web tools")
                    .disabled(settings.managed?.network != nil)
                Stepper("Maximum tool steps: \(settings.maxToolSteps)", value: $settings.maxToolSteps, in: 1...24)
                    .disabled(settings.managed?.maxToolSteps != nil)
                Picker("Goal round limit", selection: $settings.goalRoundLimit) {
                    ForEach(RunCheckpoint.roundLimits, id: \.self) { rounds in
                        Text(rounds.formatted()).tag(rounds)
                    }
                }
                .accessibilityLabel("Goal round limit")
                Text("Applies to new goals and manual continuations. Longer runs can increase provider costs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Review high-impact tools before approval", isOn: $settings.autoReviewTools)
                    .accessibilityLabel("Review high-impact tools before approval")
                    .disabled(settings.managed?.autoReview != nil)
                Text("Runs a read-only reviewer in a separate context and shows its recommendation in the approval sheet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Tool access") {
                Toggle("Shell commands", isOn: $settings.enableShell)
                    .accessibilityLabel("Shell commands")
                    .disabled(settings.managed?.enableShell != nil)
                Toggle("File reads and edits", isOn: $settings.enableFileEdits)
                    .accessibilityLabel("File reads and edits")
                    .disabled(settings.managed?.enableFileEdits != nil)
                Toggle("Computer use", isOn: $settings.enableComputerUse)
                    .accessibilityLabel("Computer use")
                    .disabled(settings.managed?.enableComputerUse != nil)
                Toggle("Browser control", isOn: $settings.enableBrowser)
                    .accessibilityLabel("Browser control")
                    .disabled(settings.managed?.enableBrowser != nil)
                Toggle("Web fetch and search", isOn: $settings.enableWeb)
                    .accessibilityLabel("Web fetch and search")
                    .disabled(settings.managed?.enableWeb != nil)
                Toggle("Task plans", isOn: $settings.enablePlan)
                    .accessibilityLabel("Task plans")
                    .disabled(settings.managed?.enablePlan != nil)
                Toggle("Language-server diagnostics and code actions", isOn: $settings.enableLSP)
                    .accessibilityLabel("Language-server diagnostics and code actions")
                Toggle("Semantic codebase search (on-device embeddings)", isOn: $settings.enableSemanticIndex)
                    .accessibilityLabel("Semantic codebase search (on-device embeddings)")
                Text("These tools are provided by Talos and work with every model. The sandbox applies to shell and file tools.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(String(localized: "Detected language servers: ") + LSPManager.availability()
                    .map { "\($0.0) " + String(localized: $0.1 ? "available" : "missing") }
                    .joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Section("Browser") {
                Button("Set Up Chrome Extension…") {
                    do {
                        let folder = try BrowserBridge.install(bundle: Bundle.main.bundleURL,
                                                               support: .applicationSupportDirectory)
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                        bridgeResult = String(localized: "In Chrome, open chrome://extensions, enable Developer mode and load the selected folder as an unpacked extension.")
                    } catch {
                        bridgeResult = error.localizedDescription
                    }
                }
                Text("Registers the helper for this Mac user and copies the extension to Application Support. Use File → Insert Saved Browser Text to preview a capture.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let bridgeResult { Text(bridgeResult).textSelection(.enabled) }
                TextField("Chrome DevTools endpoint", text: $settings.browserCDPEndpoint)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Chrome DevTools endpoint")
                Text("For browser_cdp, start Chrome with --remote-debugging-port=9222 (or the port above) and keep a tab open. Accessibility control still works without it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("macOS permissions") {
                permissionRow(
                    "Accessibility",
                    granted: accessibility,
                    open: ToolPermission.openAccessibilitySettings
                )
                permissionRow(
                    "Screen Recording",
                    granted: screenRecording,
                    open: ToolPermission.openScreenRecordingSettings
                )
                permissionRow(
                    "Microphone",
                    granted: microphone == .authorized,
                    open: DictationController.openMicrophoneSettings
                )
                permissionRow(
                    "Speech Recognition",
                    granted: speech == .authorized,
                    open: DictationController.openSpeechSettings
                )
                HStack {
                    Button("Request Accessibility") {
                        ToolPermission.requestAccessibility()
                        refreshPermissions()
                    }
                    Button("Request Screen Recording") {
                        ToolPermission.requestScreenRecording()
                        refreshPermissions()
                    }
                    Button("Request Dictation Access") {
                        Task {
                            _ = await DictationController.requestPermissions()
                            refreshPermissions()
                        }
                    }
                }
                LabeledContent("Running Talos app") {
                    HStack {
                        Text(Bundle.main.bundleURL.path)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                        }
                        .font(.caption)
                    }
                }
                if !accessibility || !screenRecording {
                    Text("If macOS lists Talos as enabled, remove the old entry, add this app, then quit and reopen it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if ToolPermission.signingTeam == nil {
                        Text("No signing team was detected. Rebuilding Talos may invalidate permissions for this copy.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button("Check Permissions Again") { refreshPermissions() }
                }
                Button("Preview activity indicator") { ComputerActivityController.shared.preview() }
                Text("Computer use needs both permissions. Shell, file, web, and plan tools do not.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear { refreshPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissions()
        }
    }

    private func permissionRow(_ name: String, granted: Bool, open: @escaping () -> Void) -> some View {
        HStack {
            Label(LocalizedStringKey(name), systemImage: granted ? "checkmark.shield" : "exclamationmark.shield")
            Spacer()
            Text(LocalizedStringKey(granted ? "Granted" : "Not granted"))
                .font(.caption)
                .foregroundStyle(granted ? .green : .secondary)
            Button("Open Settings") { open() }
                .font(.caption)
        }
    }

    private func refreshPermissions() {
        accessibility = ToolPermission.accessibility
        screenRecording = ToolPermission.screenRecording
        let current = DictationController.currentPermissions()
        microphone = current.microphone
        speech = current.speech
    }
}

private struct SkillsSettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("\(model.skills.skills.count) skills")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reload") { model.reloadSkills() }
                    Button("Open Folder") { model.skills.openFolder() }
                }

                if model.skills.skills.isEmpty {
                    Text("Add a folder containing SKILL.md under \(model.skills.directory.path).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.skills.skills) { skill in
                        Toggle(isOn: Binding(
                            get: { (skill.modelInvocable || skill.userInvocable) && !model.skills.disabled.contains(skill.path) },
                            set: { model.skills.setEnabled(skill, $0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(skill.name)
                                Text(verbatim: skill.path)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(skill.path)
                                if !skill.modelInvocable && !skill.userInvocable {
                                    Text("Disabled by skill metadata").font(.caption)
                                } else if !skill.modelInvocable {
                                    Text("Manual invocation only").font(.caption)
                                } else if !skill.userInvocable {
                                    Text("Model invocation only").font(.caption)
                                }
                                if !skill.description.isEmpty {
                                    Text(skill.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .disabled(!skill.modelInvocable && !skill.userInvocable)
                    }
                }

                Button("Create Example Skill") {
                    model.skills.createStarter()
                    model.reloadSkills()
                }
            } header: {
                Text("Local skills")
            } footer: {
                Text("Use /skill followed by a name and task. Models can load enabled skills that allow automatic use.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

private struct PluginsSettingsView: View {
    @State private var expandedCatalogs = Set<String>()
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @State private var notice: String?
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("\(model.plugins.plugins.count) plugins")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reload") { model.reloadPlugins() }
                    Button("Open Folder") { model.plugins.openFolder() }
                }

                if model.plugins.plugins.isEmpty {
                    Text("Add a folder with plugin.json under \(model.plugins.directory.path).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.plugins.plugins) { plugin in
                        HStack(spacing: 8) {
                            Toggle(isOn: Binding(
                                get: { !model.plugins.disabled.contains(plugin.path) },
                                set: { model.plugins.setEnabled(plugin, $0); model.reloadPlugins() }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(plugin.name)
                                    if !plugin.description.isEmpty {
                                        Text(plugin.description)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                            }
                            Spacer()
                            Button {
                                NSWorkspace.shared.open(URL(fileURLWithPath: plugin.path))
                            } label: {
                                Image(systemName: "folder")
                            }
                            .buttonStyle(.borderless)
                            .help("Reveal plugin folder")
                        }
                    }
                }

                Button("Create Example Plugin") {
                    model.plugins.createStarter()
                    model.reloadPlugins()
                }
            } header: {
                Text("Local plugins")
            } footer: {
                Text("A plugin can bundle skills and stdio MCP servers. Enabled plugins add their skills and tools to every model.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                DisclosureGroup("Catalog settings") {
                TextField("Catalog URL (HTTPS or localhost)", text: $settings.pluginCatalogURL)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Catalog URL")
                TextField("Ed25519 public key (base64)", text: $settings.pluginCatalogPublicKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .accessibilityLabel("Ed25519 public key")
                HStack {
                    LabeledContent("Status", value: model.plugins.remoteCatalogStatus)
                    Spacer()
                    Button("Refresh Remote Catalog") {
                        Task { await model.refreshPluginCatalogs() }
                    }
                }
                if let error = model.plugins.remoteCatalogError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                Text("Remote catalogs must be a signed envelope with base64 payload and Ed25519 signature. Plugin sources must be zip archives with a SHA-256 digest in the signed catalog.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            }

            Section {
                HStack {
                    Text(String(localized: "\(model.plugins.catalogs.reduce(0) { $0 + $1.plugins.count }) catalog plugins"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reload Catalogs") { model.reloadPlugins() }
                    Button("Open Catalog Folder") { model.plugins.openCatalogFolder() }
                }

                if model.plugins.catalogs.isEmpty {
                    Text(String(localized: "Add a catalog JSON file under \(model.plugins.catalogDirectory.path). Sources must be local plugin folders containing plugin.json."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(model.plugins.catalogs) { catalog in
                    let expanded = Binding(
                        get: { expandedCatalogs.contains(catalog.id) },
                        set: { value in
                            if value { expandedCatalogs.insert(catalog.id) }
                            else { expandedCatalogs.remove(catalog.id) }
                        }
                    )
                    DisclosureGroup(isExpanded: expanded) {
                        ForEach(catalog.plugins) { plugin in
                            marketplaceRow(plugin, catalog: catalog)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(catalog.name)
                            Text("\(catalog.plugins.count, specifier: "%lld") plugins")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityAction { expanded.wrappedValue.toggle() }
                    }
                }

                if let notice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                if let error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            } header: {
                Text("Marketplace")
            } footer: {
                Text("Catalogs are local JSON files. Installing copies the plugin folder into Talos; updates replace it; removing deletes the installed copy.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    @ViewBuilder
    private func marketplaceRow(_ plugin: CatalogPlugin, catalog: PluginCatalog) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "shippingbox")
                .foregroundStyle(.tint)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(plugin.name)
                        .font(.callout.weight(.medium))
                    Text("v\(plugin.version)")
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                }
                if !plugin.description.isEmpty {
                    Text(plugin.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let installed = model.plugins.installedPlugin(id: plugin.id) {
                    Text("Installed \(installed.version)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let dependencies = plugin.dependencies, !dependencies.isEmpty {
                    Text("Requires: \(dependencies.joined(separator: ", "))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let author = plugin.author, !author.isEmpty {
                    Text(author)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            if let installed = model.plugins.installedPlugin(id: plugin.id) {
                if model.plugins.updateAvailable(plugin) {
                    Button("Update to \(plugin.version)") {
                        Task {
                            do {
                                try await model.plugins.update(plugin, catalog: catalog.name)
                                notice = "Updated \(plugin.name) to \(plugin.version)."
                                error = nil
                                model.reloadPlugins()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    }
                } else {
                    Text("Up to date")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button("Remove", role: .destructive) {
                    do {
                        try model.plugins.uninstall(id: installed.id)
                        notice = "Removed \(plugin.name)."
                        error = nil
                        model.reloadPlugins()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
            } else {
                Button("Install") {
                    Task {
                        do {
                            try await model.plugins.install(plugin, catalog: catalog.name)
                            notice = "Installed \(plugin.name) \(plugin.version)."
                            error = nil
                            model.reloadPlugins()
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                }
            }
        }
        .padding(.vertical, 3)
    }
}

private struct MCPSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @State private var name = ""
    @State private var command = ""
    @State private var arguments = ""
    @State private var url = ""
    @State private var selectedResource: MCPResource?
    @State private var useHTTP = false
    @State private var showsCodexPicker = false
    @State private var showsCodexPreview = false
    @State private var codexPreview: CodexMCPImport.Preview?
    @State private var codexImportFailed = false

    var body: some View {
        Form {
            Section("Connected servers") {
                HStack {
                    Text(model.mcpStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Reload") {
                        Task { await model.reloadMCP() }
                    }
                }

                if settings.managedMCPLocked {
                    Text("The managed policy controls this server list.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(settings.mcpServers) { server in
                    let displayName = server.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "MCP" : server.name
                    HStack(spacing: 8) {
                        Toggle(displayName, isOn: Binding(
                            get: { server.enabled },
                            set: { value in
                                settings.setMCPEnabled(server, value)
                                Task { await model.reloadMCP() }
                            }
                        ))
                        .accessibilityLabel(Text(verbatim: displayName))
                        Text(server.url ?? ([server.command] + server.args).joined(separator: " "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button(role: .destructive) {
                            settings.removeMCPServer(server)
                            Task { await model.reloadMCP() }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .disabled(settings.managedMCPLocked)
                    }
                }
                .disabled(settings.managedMCPLocked)
            }

            if !model.mcpResources.isEmpty || !model.mcpResourceTemplates.isEmpty {
            Section("Resources") {
                HStack {
                    Text(String(localized: "Resources (\(model.mcpResources.count)) · Templates (\(model.mcpResourceTemplates.count))"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") {
                        Task { await model.refreshMCPResources() }
                    }
                }

                if model.mcpResources.isEmpty {
                    Text("This server set exposes no standalone resources.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(model.mcpResources) { resource in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: resource.isImage ? "photo" : "doc.text")
                            .foregroundStyle(.tint)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(resource.name)
                                .font(.callout.weight(.medium))
                            Text(resource.uri)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if !resource.description.isEmpty {
                                Text(resource.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer()
                        if let mime = resource.mimeType {
                            Text(mime)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Button("Open") { selectedResource = resource }
                    }
                    .padding(.vertical, 2)
                }

                if !model.mcpResourceTemplates.isEmpty {
                    DisclosureGroup("Resource templates") {
                        ForEach(model.mcpResourceTemplates) { template in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(template.name)
                                    .font(.callout)
                                Text(template.uriTemplate)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                if !template.description.isEmpty {
                                    Text(template.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            }

            Section {
                let values: [String]? = useHTTP ? [] : MCPServerConfig.parseArguments(arguments)
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("MCP server name")
                Picker("Connection", selection: $useHTTP) {
                    Text("Local command").tag(false)
                    Text("Remote URL").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Connection")
                if useHTTP {
                    TextField("HTTP URL", text: $url)
                        .textFieldStyle(.roundedBorder).accessibilityLabel("MCP HTTP URL")
                } else {
                    TextField("Command (stdio)", text: $command)
                        .textFieldStyle(.roundedBorder).accessibilityLabel("MCP command")
                    TextField("Arguments", text: $arguments)
                        .textFieldStyle(.roundedBorder).accessibilityLabel("MCP arguments")
                    if values == nil {
                        Text("Close all quotes and finish any escape sequence in Arguments.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                Button("Add Server") {
                    guard let values else { return }
                    settings.addMCPServer(MCPServerConfig(
                        name: name.isEmpty ? "MCP" : name,
                        command: useHTTP ? "" : command,
                        args: values,
                        url: useHTTP ? url : nil
                    ))
                    name = ""
                    command = ""
                    arguments = ""
                    url = ""
                    Task { await model.reloadMCP() }
                }
                .disabled(
                    settings.managedMCPLocked || values == nil
                        || (useHTTP ? url : command).trimmingCharacters(in: .whitespaces).isEmpty
                )
            } header: {
                Text("Add server")
            } footer: {
                Text("Talos supports stdio servers and Streamable HTTP MCP endpoints. Their tools are offered to every model, so connector-style servers behave like native tools.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Button("Import from Codex…") { showsCodexPicker = true }
                    .disabled(settings.managedMCPLocked)
            } footer: {
                Text("Choose a JSON export from codex mcp list --json. Remove any credentials in command arguments before importing.")
            }
        }
        .formStyle(.grouped)
        .padding()
        .sheet(item: $selectedResource) { resource in
            MCPResourceView(resource: resource)
                .environmentObject(model)
        }
        .fileImporter(isPresented: $showsCodexPicker, allowedContentTypes: [.json], onCompletion: previewCodexImport)
        .sheet(isPresented: $showsCodexPreview) {
            if let codexPreview {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Import MCP servers").font(.headline)
                    Text("Imported servers stay off until you enable them in Settings.")
                        .foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(codexPreview.servers) { server in
                                Text(server.name)
                                Text(server.url ?? ([server.command] + server.args).joined(separator: " "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            if !codexPreview.skipped.isEmpty {
                                Text("Skipped servers").font(.subheadline.weight(.semibold))
                                Text(codexPreview.skipped.joined(separator: ", "))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 240)
                    HStack {
                        Spacer()
                        Button("Cancel") { showsCodexPreview = false }
                            .keyboardShortcut(.cancelAction)
                        Button("Import") {
                            settings.importMCPServers(codexPreview.servers)
                            showsCodexPreview = false
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(codexPreview.servers.isEmpty || settings.managedMCPLocked)
                    }
                }
                .padding(20)
                .frame(width: 480)
            }
        }
        .alert("Couldn’t read the Codex MCP export", isPresented: $codexImportFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func previewCodexImport(_ selection: Result<URL, Error>) {
        do {
            let file = try selection.get()
            let scoped = file.startAccessingSecurityScopedResource()
            defer { if scoped { file.stopAccessingSecurityScopedResource() } }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let limit = 1024 * 1024
            guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
                codexImportFailed = true
                return
            }
            codexPreview = try CodexMCPImport.preview(data, existingNames: Set(settings.mcpServers.map(\.name)))
            showsCodexPreview = true
        } catch {
            codexImportFailed = true
        }
    }
}

private struct RemoteSettingsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Form {
            Section("Phone control") {
                Toggle("Enable phone control", isOn: Binding(
                    get: { model.remote.enabled },
                    set: { model.remote.setEnabled($0) }
                ))
                .accessibilityLabel("Enable phone control")

                TextField("Port", value: Binding(
                    get: { model.remote.port }, set: { model.remote.port = $0 }
                ), format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Phone control port")
                    .disabled(model.remote.enabled)
                LabeledContent("Status", value: model.remote.running ? String(localized: "Serving") : String(localized: "Off"))

                if let url = model.remote.url {
                    HStack(alignment: .top, spacing: 16) {
                        QRCodeView(text: url)
                            .frame(width: 150, height: 150)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(url)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .lineLimit(4)
                            HStack {
                                Button("Copy URL") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(url, forType: .string)
                                }
                                Button("Open") {
                                    if let url = URL(string: url) { NSWorkspace.shared.open(url) }
                                }
                                Button("New Token") {
                                    model.remote.regenerateToken()
                                }
                            }
                            .font(.caption)
                            Text("Open this on a phone on the same network. The token is the password.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("Turn this on to serve a local control page for sending prompts, stopping, and compacting the current task.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Text("The control page stays on this Mac. It is not a cloud relay, and requests require the token shown above.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

private struct QRCodeView: View {
    let text: String

    var body: some View {
        if let image = makeImage() {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(8)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(Image(systemName: "qrcode").foregroundStyle(.secondary))
        }
    }

    private func makeImage() -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let representation = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        return image
    }
}

private struct AppearanceSettingsView: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Appearance", selection: $settings.appearance) {
                    ForEach(AppAppearance.allCases) { mode in Text(mode.title).tag(mode) }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Appearance")
            }

            Section("Text") {
                LabeledContent("Transcript size") {
                    HStack(spacing: 10) {
                        Slider(value: $settings.transcriptFontSize, in: 12...20, step: 1)
                            .accessibilityLabel("Transcript size")
                        Text(settings.transcriptFontSize, format: .number.precision(.fractionLength(0)))
                            .monospacedDigit()
                            .frame(width: 24, alignment: .trailing)
                    }
                }
                Text("Applies to messages and tool output. Code stays monospaced.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Sidebar") {
                Toggle("Show chat previews", isOn: $settings.sidebarShowPreviews)
                    .accessibilityLabel("Show chat previews")
                Toggle("Show message counts", isOn: $settings.sidebarShowCounts)
                    .accessibilityLabel("Show message counts")
            }

            Section("Trackpad gestures") {
                Toggle("Enable custom swipe gestures", isOn: $settings.customGesturesEnabled)
                    .accessibilityLabel("Enable custom swipe gestures")
                Toggle("Require the Option key", isOn: $settings.gesturesRequireOption)
                    .accessibilityLabel("Require the Option key for gestures")
                    .disabled(!settings.customGesturesEnabled)
                gesturePicker("Swipe left", selection: $settings.gestureSwipeLeft)
                    .accessibilityLabel("Swipe left action")
                    .disabled(!settings.customGesturesEnabled)
                gesturePicker("Swipe right", selection: $settings.gestureSwipeRight)
                    .accessibilityLabel("Swipe right action")
                    .disabled(!settings.customGesturesEnabled)
                gesturePicker("Swipe up", selection: $settings.gestureSwipeUp)
                    .accessibilityLabel("Swipe up action")
                    .disabled(!settings.customGesturesEnabled)
                gesturePicker("Swipe down", selection: $settings.gestureSwipeDown)
                    .accessibilityLabel("Swipe down action")
                    .disabled(!settings.customGesturesEnabled)
                Text("Custom swipes supplement the keyboard shortcuts; every action remains available from the menu bar. Scrolling is never consumed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Completion") {
                Toggle("Play a sound when a task finishes", isOn: $settings.completionSound)
                    .accessibilityLabel("Play a sound when a task finishes")
                Toggle("Notify when the app is in the background", isOn: Binding(
                    get: { settings.notifyOnFinish },
                    set: { value in
                        settings.notifyOnFinish = value
                        if value {
                            NotificationManager.shared.requestAuthorization()
                        }
                    }
                ))
                .accessibilityLabel("Notify when the app is in the background")
                Text("Notifications use the macOS notification center. The app asks for permission the first time you enable them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private func gesturePicker(_ title: LocalizedStringKey, selection: Binding<GestureAction>) -> some View {
        Picker(title, selection: selection) {
            ForEach(GestureAction.allCases) { action in
                Text(action.title).tag(action)
            }
        }
    }
}

private struct UsageSettingsView: View {
    @EnvironmentObject private var usage: UsageStore
    @EnvironmentObject private var model: AppModel
    @State private var exportNotice: String?

    var body: some View {
        Form {
            Section("Tokens") {
                HStack(spacing: 18) {
                    metric("Total", usage.totalTokens)
                    metric("Prompt", usage.promptTokens)
                    metric("Completion", usage.completionTokens)
                }
                if usage.hasEstimates {
                    Text("Some counts are estimated from text length because the provider did not report usage.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Last 12 weeks") {
                let totals = usage.dailyTotals(days: 84)
                if !totals.values.contains(where: { $0 > 0 }) {
                    Text("No usage recorded yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    UsageChart(totals: totals)
                }
            }

            Section("By model") {
                if usage.modelTotals.isEmpty {
                    Text("No usage recorded yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(usage.modelTotals.enumerated()), id: \.offset) { _, entry in
                        LabeledContent(entry.model, value: TokenEstimator.format(entry.tokens))
                    }
                }
            }

            Section("Audit") {
                Text("Export sessions, token usage, policy, and hook activity as JSON.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Export Audit Log…") { exportAudit() }
                    if let exportNotice {
                        Text(exportNotice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            Section {
                Button("Clear Usage History", role: .destructive) {
                    usage.clear()
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private func exportAudit() {
        let panel = NSSavePanel()
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmm"
        panel.nameFieldStringValue = "talos-audit-\(stamp.string(from: Date())).json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try AuditExport.data(model.auditDocument())
            try data.write(to: url, options: .atomic)
            exportNotice = "Saved \(url.lastPathComponent)"
        } catch {
            exportNotice = "Export failed: \(error.localizedDescription)"
        }
    }

    private func metric(_ title: LocalizedStringKey, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(TokenEstimator.format(value))
                .font(.title3.weight(.semibold))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct UsageDay: Identifiable {
    let date: Date
    let tokens: Int
    var id: Date { date }
}

private struct UsageChart: View {
    let totals: [Date: Int]

    private let days = 84

    private var series: [UsageDay] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        return (0..<days).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return UsageDay(date: date, tokens: totals[date] ?? 0)
        }
    }

    private var peak: UsageDay? {
        series.max { $0.tokens < $1.tokens }
    }

    private var average: Int {
        let active = series.filter { $0.tokens > 0 }
        guard !active.isEmpty else { return 0 }
        // Divide first so even 84 days at Int.max yield an exact mean.
        let whole = active.reduce(0) { $0 + $1.tokens / active.count }
        let remainder = active.reduce(0) { $0 + $1.tokens % active.count }
        return whole + remainder / active.count
    }

    private var startDate: Date {
        series.first?.date ?? Date()
    }

    var body: some View {
        let peakValue = peak?.tokens ?? 0
        let peakDate = peak?.date

        Chart {
            ForEach(series) { day in
            BarMark(
                x: .value("Day", day.date, unit: .day),
                y: .value("Tokens", day.tokens)
            )
            .foregroundStyle(Color.accentColor.gradient)
            .cornerRadius(1.5)
            .accessibilityLabel(day.date.formatted(date: .abbreviated, time: .omitted))
            .accessibilityValue("\(day.tokens) tokens")
            }
            if average > 0 {
                RuleMark(y: .value("Average", average))
                    .foregroundStyle(.secondary.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .accessibilityLabel("Average active day")
                    .accessibilityValue("\(average) tokens")
            }
        }
        .chartXScale(domain: startDate...Date())
        .chartXAxis {
            AxisMarks(values: .stride(by: .weekOfYear, count: 2)) {
                AxisGridLine()
                AxisValueLabel(format: .dateTime.month(.abbreviated).day())
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let tokens = value.as(Int.self) {
                        Text(TokenEstimator.format(tokens))
                    }
                }
            }
        }
        .frame(height: 170)
        .accessibilityLabel("Daily token usage for the last 12 weeks")
        .accessibilityValue(
            peakValue > 0
                ? "Peak \(peakValue) tokens, average \(average) tokens per active day"
                : "No usage"
        )

        HStack(spacing: 6) {
            if let peakDate, peakValue > 0 {
                Text("Peak \(TokenEstimator.format(peakValue)) on \(peakDate.formatted(date: .abbreviated, time: .omitted))")
            }
            Spacer()
            Text("Average \(TokenEstimator.format(average)) per active day")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

private struct AdvancedSettingsView: View {
    @State private var confirmingClearHistory = false
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        Form {
            Section("Requests") {
                LabeledContent("Temperature") {
                    HStack(spacing: 10) {
                        Slider(value: $settings.temperature, in: 0...1.5, step: 0.1)
                            .accessibilityLabel("Temperature")
                        Text(settings.temperature, format: .number.precision(.fractionLength(1)))
                            .monospacedDigit()
                            .frame(width: 28, alignment: .trailing)
                    }
                }
                Text("Applies to local, Anthropic, and Gemini requests. OpenAI uses its model defaults.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LabeledContent("Max reply") {
                    Text("\(settings.speed.maxTokens) tokens")
                }
                Picker("Keep local model loaded", selection: $settings.keepAlive) {
                    Text("5 minutes").tag("5m")
                    Text("30 minutes").tag("30m")
                    Text("2 hours").tag("2h")
                }
                .accessibilityLabel("Keep local model loaded")
                Text("Longer keeps avoid reloading a local model between messages.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Context") {
                Toggle("Automatically compact long conversations", isOn: $settings.autoCompact)
                    .accessibilityLabel("Automatically compact long conversations")
                LabeledContent("Compact at") {
                    HStack(spacing: 10) {
                        Slider(value: $settings.compactionThreshold, in: 0.5...0.95, step: 0.05)
                            .accessibilityLabel("Compact at")
                        Text(settings.compactionThreshold, format: .percent.precision(.fractionLength(0)))
                            .monospacedDigit()
                            .frame(width: 38, alignment: .trailing)
                    }
                }
                Text("When estimated context reaches this share of the model window, Talos summarizes older messages with the same model before continuing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent("Current usage", value: model.contextUsage.label)
                Button("Compact Conversation") {
                    model.compactCurrentSession()
                }
                .disabled(model.isStreaming)
            }

            Section("Git") {
                TextField("Worktree branch prefix", text: $settings.branchPrefix)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Worktree branch prefix")
                Text("New worktrees use this prefix, for example talos/task.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("History") {
                Button("Clear All Tasks", role: .destructive) {
                    confirmingClearHistory = true
                }
                .disabled(model.hasActiveRuns)
                .confirmationDialog("Clear all tasks?", isPresented: $confirmingClearHistory) {
                    Button("Clear All Tasks", role: .destructive) { model.clearHistory() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This permanently removes all saved tasks and messages from this Mac. This cannot be undone.")
                }
                Text("Deletes saved conversation history from this Mac. Provider keys and settings are kept.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Reset") {
                Button("Restore Generation Defaults") {
                    settings.resetGeneration()
                    Task { await model.refreshCapabilities() }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
    }
}

private struct AboutSettingsView: View {
    var body: some View {
        VStack(spacing: 12) {
            Group {
                if let icon = Brand.icon {
                    Image(nsImage: icon)
                        .resizable()
                } else {
                    Image(systemName: "circle.hexagongrid.fill")
                        .resizable()
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(width: 64, height: 64)

            Text("Talos")
                .font(.title2.weight(.semibold))
            Text("Version \(version)")
                .font(.callout)
                .foregroundStyle(.secondary)

            Text("A native macOS client for the models you choose.")
                .font(.body)

            Text("Local models stay on this Mac. Hosted requests go only to the provider you configure. Talos does not train on your conversations.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)

            HStack(spacing: 16) {
                Link("Ollama", destination: URL(string: "https://ollama.com")!)
                Link("OpenAI", destination: URL(string: "https://platform.openai.com")!)
                Link("Anthropic", destination: URL(string: "https://console.anthropic.com")!)
                Link("Gemini", destination: URL(string: "https://aistudio.google.com")!)
            }
            .font(.callout)

            Spacer()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.2"
    }
}
