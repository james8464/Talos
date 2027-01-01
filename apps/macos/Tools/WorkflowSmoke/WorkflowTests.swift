@testable import Talos
import SwiftUI

@main
@MainActor
struct Workflows {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func main() {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await run()
                exit(0)
            } catch {
                print("FAIL \(error)")
                exit(1)
            }
        }
        app.run()
    }

    static func run() async throws {
        let home = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let file = SessionPersistence().fileURL
        guard WorkspacePath.contains(file, in: home), !FileManager.default.fileExists(atPath: file.path) else {
            throw Failure("This test requires an empty, isolated home")
        }
        UserDefaults.standard.setVolatileDomain([
            "mcpServers": Data("[]".utf8),
            "hooks": Data("[]".utf8), "agentProfiles": Data("[]".utf8), "activeProfile": "",
            "workspacePath": home.appendingPathComponent("project").path, "localURL": "http://127.0.0.1:" + CommandLine.arguments[2], "selectedProvider": "local",
            "selectedModel": "fixture:2b", "completionSound": false, "automaticChatTitles": false,
            "autoReviewTools": false, "notifyOnFinish": false, "enableComputerUse": false,
            "enableShell": false, "enableWeb": false, "enableBrowser": false
        ], forName: UserDefaults.argumentDomain)
        let model = AppModel(remoteServer: RemoteServer(loopbackOnly: true))
        guard model.hooks.hooks.isEmpty, model.profiles.profiles.isEmpty,
              model.memories.items.isEmpty, WorkspacePath.canonical(model.projectURL) == WorkspacePath.canonical(home.appendingPathComponent("project")) else {
            throw Failure("Unexpected workflow data (hooks \(model.hooks.hooks.count), profiles \(model.profiles.profiles.count), memories \(model.memories.items.count))")
        }
        let ui = WindowProbe(model)
        defer { ui.window.close() }
        try await ui.settingsWorkflows()
        try await ui.conversationWorkflows()
        try await ui.toolDialogs()
        try await ui.gitHubWorkflows()
        try await ui.providerWorkflows()
        try await ui.appBridge()
    }
}

/// Use AppKit's accessibility tree in-process. No screen capture, focus changes,
/// global events or interaction with another process, even when a label is absent.
@MainActor
final class WindowProbe {
    typealias Failure = Workflows.Failure
    let model: AppModel
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 940),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    init(_ model: AppModel) {
        self.model = model
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.orderBack(nil)
    }

    func show<V: View>(_ view: V) async throws {
        let root = view.environmentObject(model).environmentObject(model.settings)
            .environmentObject(model.usage).environmentObject(model.recentDocuments)
        window.contentView = NSHostingView(rootView: root)
        try await settle()
    }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(120))
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func wait(_ description: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw Failure("Timeout waiting for \(description)") }
            try await settle()
        }
    }

    struct Control {
        let element: AXUIElement
        let role: String
        let text: [String]
        var enabled: Bool {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, "AXEnabled" as CFString, &value) == .success
                && (value as? Bool) == true
        }
    }

    func controls() -> [Control] {
        func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
            return result
        }
        var result = [Control]()
        func visit(_ element: AXUIElement, _ depth: Int = 0) {
            guard depth < 32, result.count < 2500 else { return }
            let text = ["AXTitle", "AXDescription", "AXValue", "AXHelp", "AXPlaceholderValue"].compactMap { attribute(element, $0) as? String }
            result.append(Control(element: element, role: attribute(element, "AXRole") as? String ?? "", text: text))
            for child in attribute(element, "AXChildren") as? [AXUIElement] ?? [] {
                visit(child, depth + 1)
            }
        }
        let app = AXUIElementCreateApplication(getpid())
        for root in attribute(app, "AXWindows") as? [AXUIElement] ?? [] { visit(root) }
        return result
    }

    func expect(_ text: String, role: String? = nil, enabled: Bool = false,
                timeout: Duration = .seconds(4)) async throws -> Control {
        let deadline = ContinuousClock.now + timeout
        // The last settle may cross the deadline. Inspect that snapshot too,
        // and use the same snapshot for diagnostics on failure.
        var snapshot = controls()
        while true {
            if let item = snapshot.first(where: {
                (role == nil || $0.role == role) && $0.text.contains(text) && (!enabled || $0.enabled)
            }) { return item }
            guard ContinuousClock.now < deadline else { break }
            try await settle()
            snapshot = controls()
        }
        let visible = snapshot.filter { ["AXButton", "AXHeading", "AXStaticText"].contains($0.role) }
        let labels = visible.flatMap(\.text).filter { !$0.contains("#token=") }
        throw Failure("Missing \(text). Visible labels \(labels.suffix(26))")
    }

    func press(_ text: String, role: String = "AXButton") async throws {
        let item = try await expect(text, role: role, enabled: true)
        guard AXUIElementPerformAction(item.element, "AXPress" as CFString) == .success else {
            throw Failure("Unable to press \(text)")
        }
        try await settle()
    }

    func closeSheet(_ label: String = "Cancel") async throws {
        try await wait("sheet to open") { !window.sheets.isEmpty }
        try await press(label)
        try await wait("sheet to close") { window.sheets.isEmpty }
    }

    func settingsWorkflows() async throws {
        model.memories.add(kind: .memory, text: "Fixture memory")
        model.memories.add(kind: .goal, text: "Fixture goal", goalStatus: .active)
        model.memories.add(kind: .goal, text: "Finished goal", goalStatus: .completed)
        model.chronicle.record(.filesChanged, summary: "Modified fixture", generateSuggestions: false)
        let hook = HookDefinition(name: "Fixture hook", event: .preToolUse, command: "true",
                                  matcher: "read_file", enabled: false)
        model.hooks.add(hook)
        model.hooks.record(hook, event: .preToolUse, status: "Skipped", output: "Fixture event")
        model.usage.record(TokenUsage(prompt: 32, completion: 16, estimated: true, tokenizer: true),
                           provider: .local, model: "fixture:2b", sessionID: model.selectedID)
        try await show(SettingsView())
        for section in SettingsSection.allCases {
            if section == .mcp {
                let server = MCPServerConfig(name: "Offline fixture", enabled: false)
                model.settings.addMCPServer(server)
                model.mcpResources = [MCPResource(serverID: server.id, serverName: server.name, uri: "fixture://notes",
                                                 name: "Notes", description: "Saved notes", mimeType: "text/plain")]
                model.mcpResourceTemplates = [MCPResourceTemplate(
                    serverID: server.id, serverName: server.name, uriTemplate: "fixture://notes/{id}",
                    name: "Note by ID", description: "A single note", mimeType: "text/plain"
                )]
            }
            model.settingsSection = section
            try await settle()
            try await wait("settings \(section.title)") { window.title == section.title }
            let headings: [SettingsSection: String] = [
                .general: "Reasoning", .projects: "Current project", .models: "Selected model",
                .providers: "Subscriptions", .tools: "Tool access", .profiles: "Profiles", .hooks: "Recent hook runs",
                .memory: "Goals", .chronicle: "Recent activity", .policy: "Search paths", .plugins: "Marketplace",
                .mcp: "Add server", .remote: "Phone control", .appearance: "Trackpad gestures",
                .usage: "By model", .advanced: "Requests"
            ]
            if let heading = headings[section] { _ = try await expect(heading, role: "AXHeading") }
            switch section {
            case .advanced:
                model.settings.temperature = 0.1
                model.settings.keepAlive = "5m"
                try await press("Restore Generation Defaults")
                guard model.settings.temperature == 0.7, model.settings.keepAlive == "30m" else {
                    throw Failure("Generation defaults not restored")
                }
            case .mcp:
                _ = try await expect("fixture://notes")
                let disclosure = try await expect("Resource templates", role: "AXDisclosureTriangle")
                guard disclosure.enabled else { throw Failure("Resource templates are disabled") }
                _ = try await expect("Resources (1) · Templates (1)")
                guard let server = model.settings.mcpServers.first, !server.enabled else {
                    throw Failure("Offline fixture unexpectedly activated")
                }
                try await editField("MCP command", "/usr/bin/false")
                try await editField("MCP arguments", "'unfinished")
                _ = try await expect("Close all quotes and finish any escape sequence in Arguments.")
                let invalid = try await expect("Add Server", role: "AXButton")
                guard !invalid.enabled else { throw Failure("Malformed MCP arguments accepted") }
                try await editField("MCP arguments", "'quoted argument'")
                _ = try await expect("Add Server", role: "AXButton", enabled: true)
                try await editField("MCP command", " ")
                guard try await !expect("Add Server", role: "AXButton").enabled else {
                    throw Failure("Whitespace-only command accepted")
                }
                model.settings.removeMCPServer(server)
                model.mcpResources = []
                model.mcpResourceTemplates = []
            case .profiles:
                try await press("Save Current Settings as Profile…")
                try await closeSheet("Save and Apply")
                guard model.profiles.active?.name == "Profile" else { throw Failure("Profile did not activate") }
                try await press("Clear Active Profile")
                guard model.profiles.active == nil else { throw Failure("Profile stayed active") }
                try await press("Edit")
                try await closeSheet("Save")
                try await press("Apply")
                guard model.profiles.active != nil else { throw Failure("Saved profile not applied") }
            case .memory:
                try await press("Add Memory…")
                try await closeSheet()
                try await press("Add Goal…")
                try await closeSheet()
                try await press("Edit")
                try await closeSheet("Save")
                try await press("Clear Completed Goals")
                guard model.memories.goals.count == 1, model.memories.memories.count == 1 else {
                    throw Failure("Clearing completed goals affected other items")
                }
            case .hooks:
                try await press("Add Hook")
                try await closeSheet()
                try await press("Edit")
                try await closeSheet("Save")
                guard model.hooks.hooks.count == 1, !model.hooks.hooks[0].enabled else {
                    throw Failure("Hook editing changed activation or count (\(model.hooks.hooks.count))")
                }
            case .chronicle:
                model.settings.chronicleEnabled = true
                try await settle()
                try await press("Generate Suggestions Now")
                _ = try await expect("Review working tree changes")
                try await press("Clear History")
                try await press("Clear Suggestions")
                guard model.chronicle.events.isEmpty, model.chronicle.suggestions.isEmpty else {
                    throw Failure("Chronicle reset did not clear both lists")
                }
            case .skills:
                try await press("Create Example Skill")
                try await press("Reload")
            case .remote:
                try await phoneControl()
            case .plugins:
                try await marketplace()
                try await press("Create Example Plugin")
                try await press("Reload")
            default: break
            }
        }
        try await searchSettings()
        for provider in Provider.allCases {
            try await show(ProviderEditor(provider: provider))
            _ = try await expect(provider.title)
            _ = try await expect("Done", role: "AXButton")
        }
        print("PASS settings, profile editing, memory, hooks, skills, plugins, activity and providers")
    }
}
