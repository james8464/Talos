import AppKit
import ApplicationServices
import Foundation

// Live French localization regression for Talos.
//
// Usage (from the repository root):
//   make localization-eval
//   make localization-surfaces   (background, no keyboard or clicks)
//   swiftc apps/macos/Tools/LocalizationEval/main.swift -o /tmp/talos-ui
//   /tmp/talos-ui --release-smoke [path/to/Talos.app]   (after make release-local)
//   /tmp/talos-ui --release-live qwen3.5:4b-q4_K_M [path/to/Talos.app]
//     (opt in to one real Chat turn on a small, installed local Ollama model)
//
// Requires Accessibility permission for the terminal. Launches the built app
// with AppleLanguages=fr, then visits the main window, menu bar, dialogs,
// sheets, and every Settings page. It fails on app-owned English UI strings,
// missing French labels, or unlabeled interactive controls. The language
// override belongs only to the fixture process launched by this script.

struct Violation {
    let page: String
    let message: String
}

let bundleID = "app.talos.localization." + UUID().uuidString
let pageTitleKeys = [
    "General", "Projects", "Models", "Providers", "Tools", "Profiles",
    "Hooks", "Memory", "Chronicle", "Policy",
    "Skills", "Plugins", "MCP", "Remote", "Appearance", "Usage", "Advanced", "About",
]
let brandAllowlist: Set<String> = [
    "Talos", "MCP", "Git", "GitHub", "Ollama", "OpenAI", "Anthropic", "Gemini",
    "OpenCode Go", "Keychain", "Finder", "macOS", "Ed25519", "SHA-256", "JSON-RPC",
]
let systemSubroles: Set<String> = [
    "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton",
    "AXIncrementArrow", "AXDecrementArrow", "AXIncrementPage", "AXDecrementPage",
]
let interactiveRoles: Set<String> = [
    "AXButton", "AXTextField", "AXTextArea", "AXCheckBox", "AXPopUpButton",
    "AXMenuButton", "AXSlider", "AXRadioButton", "AXComboBox", "AXLink",
    "AXSegmentedControl", "AXDisclosureTriangle",
]

func attr(_ element: AXUIElement, _ key: String) -> AnyObject? {
    var value: AnyObject?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value
}

func string(_ element: AXUIElement, _ key: String) -> String? {
    if let value = attr(element, key) as? String, !value.isEmpty, value != " " { return value }
    return nil
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    (attr(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

func windows(_ app: AXUIElement) -> [AXUIElement] {
    children(app).filter { string($0, kAXRoleAttribute) == "AXWindow" }
}

func normalized(_ text: String) -> String { text.precomposedStringWithCanonicalMapping }

var frenchValues = Set<String>()

func isLocalized(_ text: String) -> Bool {
    if frenchValues.contains(text) { return true }
    return text.unicodeScalars.contains { (0x00C0...0x017F).contains($0.value) }
}

func key(_ code: CGKeyCode, flags: CGEventFlags) {
    // NSRunningApplication caches activation state until the main run loop
    // processes updates. A sleeping command-line harness can miss launch.
    let deadline = ContinuousClock.now + .seconds(3)
    let retryAfter = ContinuousClock.now + .milliseconds(500)
    var requestedActivation = false
    repeat {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        guard !surfacesOnly, let target = fixture, target.bundleIdentifier == bundleID, !target.isTerminated else {
            print("The disposable test window is no longer available.")
            finish(1)
        }
        if target.isActive, NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
            break
        }
        // Closing a sheet or helper can temporarily return focus to its
        // launcher. Request activation once, then recheck before sending input.
        if !requestedActivation, ContinuousClock.now >= retryAfter {
            requestedActivation = true
            target.activate(options: [.activateAllWindows])
        }
    } while ContinuousClock.now < deadline
    guard let fixture, fixture.bundleIdentifier == bundleID, fixture.isActive, !fixture.isTerminated,
          NSWorkspace.shared.frontmostApplication?.processIdentifier == fixture.processIdentifier,
          let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
        print("The test app lost focus or could not receive key \(code).")
        finish(1)
    }
    down.flags = flags
    up.flags = flags
    down.postToPid(fixture.processIdentifier)
    up.postToPid(fixture.processIdentifier)
}

func activate(_ pid: pid_t) {
    NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
}

guard AXIsProcessTrusted() else {
    print("ACCESSIBILITY_PERMISSION_REQUIRED")
    print("Grant Accessibility to your terminal in System Settings → Privacy & Security → Accessibility.")
    exit(3)
}

let catalogPath = "apps/macos/Talos/Localizable.xcstrings"
guard let catalogData = try? Data(contentsOf: URL(fileURLWithPath: catalogPath)),
      let catalog = try? JSONSerialization.jsonObject(with: catalogData) as? [String: Any],
      let strings = catalog["strings"] as? [String: Any] else {
    print("Could not read \(catalogPath). Run from the repository root.")
    exit(2)
}

func localizedValue(_ key: String) -> String? {
    guard let entry = strings[key] as? NSDictionary,
          let localizations = entry["localizations"] as? NSDictionary,
          let french = localizations["fr"] as? NSDictionary,
          let unit = french["stringUnit"] as? NSDictionary,
          let value = unit["value"] as? String else { return nil }
    return value
}

var englishKeys = Set<String>()
for key in strings.keys {
    guard let value = localizedValue(key) else { continue }
    frenchValues.insert(value)
    if value != key,
       key.rangeOfCharacter(from: CharacterSet.letters) != nil,
       !brandAllowlist.contains(key) {
        englishKeys.insert(key)
    }
}

func french(_ key: String) -> String {
    localizedValue(key) ?? key
}

let pageTitles = pageTitleKeys.map(french)

let surfacesOnly = CommandLine.arguments.contains("--surfaces-only")
let releaseSmoke = CommandLine.arguments.contains("--release-smoke")
var paths = CommandLine.arguments.dropFirst().filter { !["--surfaces-only", "--release-smoke"].contains($0) }
let liveModel: String?
let liveEndpoint = "http://127.0.0.1:11434"
if let index = paths.firstIndex(of: "--release-live") {
    guard !surfacesOnly, !releaseSmoke, index + 1 < paths.count,
          paths[index + 1].range(of: #"^[A-Za-z0-9][A-Za-z0-9._/-]*:[A-Za-z0-9][A-Za-z0-9._-]*$"#,
                                 options: .regularExpression) != nil,
          !paths[index + 1].lowercased().contains("cloud") else {
        print("--release-live requires one installed local model tag and cannot be combined with other modes.")
        exit(2)
    }
    liveModel = paths[index + 1]
    paths.removeSubrange(index...index + 1)
} else {
    liveModel = nil
}
guard !(surfacesOnly && releaseSmoke), paths.count <= 1, paths.first?.hasPrefix("--") != true else {
    print("Usage: localization-eval [--surfaces-only | --release-smoke | --release-live MODEL] [path/to/Talos.app]")
    exit(2)
}
let defaultApp = releaseSmoke || liveModel != nil ? "apps/macos/.build/Release/Talos.app" : "apps/macos/.build/Build/Products/Debug/Talos.app"
let sourceApp = URL(fileURLWithPath: paths.first ?? defaultApp)
    .resolvingSymlinksInPath().standardizedFileURL
guard Bundle(url: sourceApp)?.bundleIdentifier == "app.talos.macos" else {
    print("APP_NOT_FOUND: \(sourceApp.path)")
    print("Build Talos or pass the path to the Talos.app you want to test.")
    exit(2)
}
var fixture: NSRunningApplication?

// Keep launches away from real conversations, project folders, providers and
// credentials. A fresh Git repository enables the worktree sheet offline.
let fixtureHome = FileManager.default.temporaryDirectory
    .appendingPathComponent("TalosLocalization-\(UUID().uuidString)", isDirectory: true)
    .resolvingSymlinksInPath()
// Project names are user data. A catalog key here would look like untranslated UI.
let workspace = fixtureHome.appendingPathComponent("TalosFixture", isDirectory: true)
let appURL = fixtureHome.appendingPathComponent("Talos.app", isDirectory: true)
let nativeHost = appURL.appendingPathComponent("Contents/Helpers/TalosNativeHost")
do {
    try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    // cfprefsd may return the signed-in user's settings even with an
    // isolated HOME. Never load personal connectors or update that domain.
    try FileManager.default.copyItem(at: sourceApp, to: appURL)
    let plist = appURL.appendingPathComponent("Contents/Info.plist")
    let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any]
    guard var updated = info else { finish(2) }
    updated["CFBundleIdentifier"] = bundleID
    try PropertyListSerialization.data(fromPropertyList: updated, format: .binary, options: 0).write(to: plist)
    // A local build can be unsigned. Sign the embedded helper first so the
    // outer signature covers the exact binary used for the browser check.
    guard nativeHost.resolvingSymlinksInPath().path == nativeHost.path,
          FileManager.default.isExecutableFile(atPath: nativeHost.path) else {
        print("Missing embedded TalosNativeHost executable.")
        finish(2)
    }
    for target in [nativeHost, appURL] {
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        var arguments = ["--force", "--sign", "-"]
        if releaseSmoke || liveModel != nil { arguments += ["--preserve-metadata=entitlements,flags,runtime"] }
        sign.arguments = arguments + [target.path]
        try sign.run()
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else { finish(2) }
    }
    let git = Process()
    git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    git.arguments = ["init", "--quiet", "--template=", workspace.path]
    git.environment = ["HOME": fixtureHome.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1"]
    try git.run()
    git.waitUntilExit()
    guard git.terminationStatus == 0 else { finish(2) }
} catch {
    print("Could not prepare the isolated workspace: \(error.localizedDescription)")
    finish(2)
}

func terminateApp() {
    guard let app = fixture else { return }
    fixture = nil
    if !app.isTerminated { app.terminate() }
    for _ in 0..<30 where !app.isTerminated {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    if !app.isTerminated { app.forceTerminate() }
}

func finish(_ code: Int32) -> Never {
    terminateApp()
    UserDefaults.standard.removePersistentDomain(forName: bundleID)
    try? FileManager.default.removeItem(at: fixtureHome)
    exit(code)
}

enum BrowserCapture {
    static let host = "fixture.example.invalid"
    static let title = "Fixture 73"
    static let selection = "Extrait choisi 🌲"
    static let page = "Texte hors sélection"
    static let quote = host + "\n> " + selection

    // Use Chrome's length-prefixed native messaging protocol. Writing the
    // snapshot directly would skip packaging, framing and storage regressions.
    static func save() throws {
        let params = ["url": "https://\(host)/private-path?token=private-query#private-fragment",
                      "title": title, "selection": selection, "text": page + "\n" + selection]
        let body = try JSONSerialization.data(withJSONObject: ["action": "page", "params": params])
        var count = UInt32(body.count).littleEndian
        let request = withUnsafeBytes(of: &count) { Data($0) } + body
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = nativeHost
        process.currentDirectoryURL = fixtureHome
        process.environment = ["HOME": fixtureHome.path, "CFFIXED_USER_HOME": fixtureHome.path,
                               "PATH": "/usr/bin:/bin"]
        process.standardInput = input
        process.standardOutput = output
        let stopped = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in stopped.signal() }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try input.fileHandleForWriting.write(contentsOf: request)
        try input.fileHandleForWriting.close()
        guard stopped.wait(timeout: .now() + 10) == .success, process.terminationStatus == 0,
              let reply = try output.fileHandleForReading.readToEnd(), reply.count >= 4,
              reply.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }).littleEndian == reply.count - 4,
              let result = try JSONSerialization.jsonObject(with: reply.dropFirst(4)) as? [String: Any],
              result["ok"] as? Bool == true, result["selection"] as? String == selection,
              result["text"] as? String == params["text"], let path = result["path"] as? String,
              URL(fileURLWithPath: path).resolvingSymlinksInPath() ==
                fixtureHome.appendingPathComponent("Library/Application Support/Talos/browser/page-context.json"),
              FileManager.default.fileExists(atPath: path) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}

func launchApp(surface: String? = nil) -> NSRunningApplication? {
    terminateApp()
    let existing = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
    let launch = Process()
    launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    var arguments = ["-n", "-a", appURL.path,
                     "--env", "HOME=\(fixtureHome.path)", "--env", "CFFIXED_USER_HOME=\(fixtureHome.path)"]
    if surfacesOnly { arguments.insert("-g", at: 0) }
    if let profile = ProcessInfo.processInfo.environment["LLVM_PROFILE_FILE"] {
        arguments += ["--env", "LLVM_PROFILE_FILE=\(profile)"]
    }
    if let surface { arguments += ["--env", "TALOS_TEST_SURFACE=\(surface)"] }
    arguments += ["--args", "-AppleLanguages", "(fr)", "-AppleLocale", "fr_FR",
                  "-workspacePath", workspace.path, "-localURL", liveModel == nil ? "http://127.0.0.1:1" : liveEndpoint,
                  "-selectedProvider", "local", "-remoteEnabled", "NO", "-automaticChatTitles", "NO",
                  "-exactProviderTokenCounting", "NO", "-NSQuitAlwaysKeepsWindows", "NO"]
    if let liveModel {
        arguments += ["-selectedModel", liveModel, "-temperature", "0", "-menuBarEnabled", "NO",
                      "-enableShell", "NO", "-enableFileEdits", "NO", "-enableComputerUse", "NO",
                      "-enableWeb", "NO", "-enableBrowser", "NO", "-enablePlan", "NO",
                      "-enableLSP", "NO", "-enableSemanticIndex", "NO", "-completionSound", "NO"]
    }
    launch.arguments = arguments
    do {
        try launch.run()
        launch.waitUntilExit()
        guard launch.terminationStatus == 0 else { return nil }
    } catch {
        print("APP_LAUNCH_ERROR: \(error.localizedDescription)")
        return nil
    }
    for _ in 0..<80 {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first(where: {
            !existing.contains($0.processIdentifier)
                && $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == appURL
        }) {
            fixture = app
            // Launch Services can return a PID well before SwiftUI publishes
            // the first accessibility tree, especially on a cold launch.
            if !surfacesOnly { activate(app.processIdentifier) }
            let element = AXUIElementCreateApplication(app.processIdentifier)
            let deadline = Date().addingTimeInterval(45)
            repeat {
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                if app.isTerminated { return nil }
                guard app.isFinishedLaunching else { continue }
                let roots = children(element)
                if roots.contains(where: { string($0, kAXRoleAttribute) == "AXWindow" && !children($0).isEmpty }),
                   surfacesOnly || roots.contains(where: { string($0, kAXRoleAttribute) == "AXMenuBar" }) {
                    return app
                }
            } while Date() < deadline
            print("Timed out waiting for the isolated app window.")
            terminateApp()
            return nil
        }
        usleep(250_000)
    }
    return nil
}

// Require local weights before opening the live fixture. Ollama's catalog can
// also contain remote aliases. Never follow a redirect or use a proxy here.
func locallyInstalled(_ model: String) -> Bool {
    let request = Process()
    let output = Pipe()
    request.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    request.arguments = ["--disable", "--silent", "--fail", "--max-time", "8", "--noproxy", "*",
                         "--max-filesize", "4194304", liveEndpoint + "/api/tags"]
    request.environment = ["HOME": fixtureHome.path]
    request.standardOutput = output
    request.standardError = FileHandle.nullDevice
    do {
        try request.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        request.waitUntilExit()
        guard request.terminationStatus == 0,
              let tags = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = tags["models"] as? [[String: Any]] else { return false }
        let matches = models.filter { $0["name"] as? String == model }
        guard matches.count == 1, let entry = matches.first else { return false }
        return entry["remote_model"] == nil && entry["remote_host"] == nil &&
            (entry["size"] as? Int ?? 0) > 1_000_000
    } catch {
        return false
    }
}

if let liveModel {
    // A managed app can override the provider or run hooks on startup.
    // Skip such machines instead of changing or bypassing their policy.
    let policies = ["/Library/Application Support/Talos/policy.json", "/etc/talos/policy.json"]
    let overrides = ["TALOS_POLICY_FILE", "TALOS_MANAGED_PREFS_FILE", "TALOS_MANAGED_PREFS_DOMAIN"]
    let managed = [kCFPreferencesAnyHost, kCFPreferencesCurrentHost].contains { host in
        guard let keys = CFPreferencesCopyKeyList("app.talos.macos" as CFString, kCFPreferencesAnyUser, host) else { return false }
        return CFArrayGetCount(keys) > 0
    }
    guard !managed, !policies.contains(where: FileManager.default.fileExists(atPath:)),
          !overrides.contains(where: { ProcessInfo.processInfo.environment[$0] != nil }) else {
        print("RELEASE_LIVE_FAILED: managed settings prevent an isolated test.")
        finish(1)
    }
    guard locallyInstalled(liveModel) else {
        print("RELEASE_LIVE_FAILED: expected local weights were unavailable.")
        finish(1)
    }
}

guard let running = launchApp() else {
    print("APP_LAUNCH_FAILED")
    finish(1)
}
if !surfacesOnly { activate(running.processIdentifier) }
var appElement: AXUIElement! = AXUIElementCreateApplication(running.processIdentifier)
let fixtureHistory = fixtureHome.appendingPathComponent("Library/Application Support/Talos/sessions.json")
for _ in 0..<200 where !FileManager.default.fileExists(atPath: fixtureHistory.path) { usleep(100_000) }
guard FileManager.default.fileExists(atPath: fixtureHistory.path) else {
    print("Could not verify isolated chat storage. Stopping before UI interaction.")
    finish(1)
}

var violations: [Violation] = []
var visited = Set<CFHashCode>()

func label(_ element: AXUIElement) -> String? {
    string(element, kAXTitleAttribute)
        ?? string(element, kAXDescriptionAttribute)
        ?? string(element, kAXHelpAttribute)
        ?? string(element, "AXPlaceholderValue")
        ?? string(element, kAXValueAttribute)
}

func collect(_ root: AXUIElement, page: String) -> (localized: Int, english: Int, unlabeled: Int, labels: [String]) {
    visited.removeAll()
    var localized = 0
    var english = 0
    var unlabeled = 0
    var labels: [String] = []

    func walk(_ element: AXUIElement, _ depth: Int) {
        guard depth < 60 else { return }
        let hash = CFHash(element)
        if visited.contains(hash) { return }
        visited.insert(hash)
        let role = string(element, kAXRoleAttribute) ?? ""
        if ["AXMenuBar", "AXMenu", "AXMenuItem", "AXMenuBarItem"].contains(role) { return }

        if let text = label(element) {
            labels.append(text)
            if isLocalized(text) { localized += 1 }
            if englishKeys.contains(text) {
                english += 1
                violations.append(Violation(page: page, message: "English UI string: \(text)"))
            }
        }

        if interactiveRoles.contains(role) {
            let subrole = string(element, "AXSubrole") ?? ""
            if !systemSubroles.contains(subrole) && role != "AXDisclosureTriangle" {
                let name = string(element, kAXTitleAttribute)
                    ?? string(element, kAXDescriptionAttribute)
                    ?? string(element, kAXHelpAttribute)
                    ?? string(element, "AXPlaceholderValue")
                if name == nil {
                    unlabeled += 1
                    violations.append(Violation(page: page, message: "Unlabeled \(role)"))
                }
            }
        }
        for child in children(element) { walk(child, depth + 1) }
    }
    walk(root, 0)
    return (localized, english, unlabeled, labels)
}

func reportResults() -> Never {
    if violations.isEmpty {
        print("FAILURES: 0")
        finish(0)
    }
    print("FAILURES: \(violations.count)")
    for violation in violations {
        print("  [\(violation.page)] \(violation.message)")
    }
    finish(1)
}

func checkDialogs() {
    checkHookedSurface("terminal", name: "Project terminal", required: [
        french("Project terminal"), french("Clear output"), french("Close terminal")
    ])
    checkHookedSurface("smallmodel", name: "Small model in Chat", required: [
        french("Small model"), french("The model’s performance is separate from Talos. Smaller models may miss steps, make mistakes or skip tools."),
        french("Change model"), french("Dismiss model warning")
    ])
    checkHookedSurface("sidechat", name: "Side chat", required: [french("Side chat"), french("Close side chat")])
    checkHookedSurface("background", name: "Background Tasks", required: [
        french("Background Tasks"), french("No background tasks"),
    ])
    checkHookedSurface("worktrees", name: "Worktree Manager", required: [
        french("Worktrees"), french("New Worktree…"),
    ])
    checkHookedSurface("resource", name: "MCP Resource", required: [
        "fixture://sample", french("Reload"), french("Close"),
    ])
    checkProjectFileSearch()
    checkHookedSurface("transcript", name: "Transcript", required: [
        "let answer = 4", french("Copy Code"), french("Copy response"), french("Retry This Message"),
    ])
    checkHookedSurface("approval", name: "Approval Sheet", required: [
        french("Allow Once"), french("Deny"),
    ])
    checkHookedSurface("elicitation", name: "MCP Elicitation", required: [
        french("Decline"), french("Continue"),
    ])
    checkHookedSurface("sampling", name: "MCP Sampling", required: [
        french("Decline"), french("Allow for This Session"),
    ])
    checkHookedSurface("recent", name: "Recent Documents", required: [french("Recent Documents")])
    checkHookedSurface("provider", name: "Provider Editor", required: [french("Credential")])
    checkHookedSurface("hooktrust", name: "Hook Trust", required: [
        french("Trust this hook?"), french("Skip"),
    ])
    checkHookedSurface("mcpapp", name: "MCP App", required: [
        french("Reload"), french("Close"),
    ])
}

private struct LiveSnapshot: Decodable {
    struct Message: Decodable {
        let id: UUID
        let parentID: UUID?
        let role: String
        let text: String
        let model: String?
        let isStreaming: Bool
        let attachments: [String]
        let attachmentPath: String?
        let attachmentText: String?
    }
    struct Session: Decodable {
        struct Run: Decodable {
            let status: String
            let completedSteps: Int
        }
        let id: UUID
        let projectPath: String
        let chatOnly: Bool
        let messages: [Message]
        let queue: [Queued]
        let runCheckpoint: Run?
        struct Queued: Decodable {}
    }
    struct Usage: Decodable {
        let sessionID: UUID
        let provider: String
        let model: String
        let promptTokens: Int
        let completionTokens: Int
        let estimated: Bool
    }
    let selectedID: UUID
    let sessions: [Session]
}

func checkReleaseLive(_ model: String) -> Never {
    func fail(_ stage: String) -> Never {
        print("RELEASE_LIVE_FAILED: \(stage)")
        finish(1)
    }
    func wait(_ stage: String, seconds: TimeInterval = 12, until ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            guard !running.isTerminated else { fail("fixture terminated") }
            if ready() { return }
        } while Date() < deadline
        fail(stage)
    }
    let display = "Local · " + model
    let format = french("Model — %@")
    let expectedHelp = format.replacingOccurrences(of: "%@", with: display)
    func selected() -> Bool {
        guard let window = mainWindow() else { return false }
        return findElement(window) { control in
            guard string(control, kAXRoleAttribute) == "AXButton",
                  let help = string(control, kAXHelpAttribute),
                  help.hasPrefix(format.components(separatedBy: "%@")[0]) else { return false }
            guard help == expectedHelp else { fail("unexpected provider or model") }
            return true
        } != nil
    }
    func verifyTarget(_ control: AXUIElement) {
        var pid: pid_t = 0
        guard running.bundleIdentifier == bundleID, running.isActive, !running.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier,
              AXUIElementGetPid(control, &pid) == .success, pid == running.processIdentifier,
              selected() else { fail("lost isolated target or model selection") }
    }
    let usageURL = fixtureHistory.deletingLastPathComponent().appendingPathComponent("usage.json")
    let decoder = JSONDecoder()
    func history() -> LiveSnapshot.Session {
        guard let data = try? Data(contentsOf: fixtureHistory),
              let snapshot = try? decoder.decode(LiveSnapshot.self, from: data),
              snapshot.sessions.count == 1, let chat = snapshot.sessions.first,
              snapshot.selectedID == chat.id, chat.projectPath == workspace.path, chat.queue.isEmpty,
              chat.messages.count <= 2, chat.messages.allSatisfy({
                  $0.attachments.isEmpty && $0.attachmentPath == nil && $0.attachmentText == nil &&
                  ($0.role == "user" || ($0.role == "assistant" && $0.model == display))
              }) else { fail("unexpected history, provider, model or attachments") }
        return chat
    }
    let send = french("Send message")
    func submit(_ text: String, inChat: Bool) {
        guard let field = composer(in: appElement, text: "") else { fail("missing empty composer") }
        verifyTarget(field)
        // Address only this app's editable control. Do not use the clipboard
        // or synthesize any keyboard events, including Return.
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString) == .success ||
              AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) == .success
        else { fail("composer rejected accessibility input") }
        wait("composer did not accept the exact draft") {
            guard let target = button(send) else { return false }
            return composer(in: appElement, text: text) != nil && attr(target, kAXEnabledAttribute) as? Bool == true
        }
        let chat = history()
        guard chat.chatOnly == inChat, chat.messages.isEmpty, chat.runCheckpoint == nil,
              !FileManager.default.fileExists(atPath: usageURL.path), let target = button(send) else {
            fail("unexpected work before submission")
        }
        verifyTarget(target)
        guard AXUIElementPerformAction(target, kAXPressAction as CFString) == .success else { fail("send action failed") }
    }
    wait("missing local model picker") { selected() && running.isActive }
    submit("/chat", inChat: false)
    wait("Chat mode did not persist") { history().chatOnly && composer(in: appElement, text: "") != nil }
    let warning = ["Small model", "The model’s performance is separate from Talos. Smaller models may miss steps, make mistakes or skip tools.",
                   "Change model", "Dismiss model warning"].map(french)
    wait("small model warning missing in Chat") {
        guard let window = mainWindow() else { return false }
        return warning.allSatisfy { value in findElement(window) { label($0)?.contains(value) == true } != nil }
    }
    let nonce = "OK" + String(Int.random(in: 100000...999999))
    let prompt = "Reply with exactly \(nonce) and nothing else. No quotes or punctuation."
    submit(prompt, inChat: true)
    wait("local reply timed out", seconds: 180) {
        let chat = history()
        guard chat.chatOnly else { fail("Chat mode changed") }
        guard let run = chat.runCheckpoint else { return false }
        guard run.completedSteps == 0, ["running", "completed"].contains(run.status),
              chat.messages.first?.role == "user", chat.messages.first?.text == prompt else {
            fail("unexpected turn, failed request or tool activity")
        }
        guard run.status == "completed" else { return false }
        guard chat.messages.count == 2, let answer = chat.messages.last, answer.role == "assistant",
              answer.parentID == chat.messages.first?.id, !answer.isStreaming,
              answer.text.trimmingCharacters(in: .whitespacesAndNewlines) == nonce else {
            fail("completed history did not match the synthetic challenge")
        }
        guard let data = try? Data(contentsOf: usageURL), let records = try? decoder.decode([LiveSnapshot.Usage].self, from: data),
              records.count == 1, let record = records.first, record.sessionID == chat.id,
              record.provider == "local", record.model == model, !record.estimated,
              record.promptTokens > 0, record.completionTokens > 0 else { fail("local usage verification") }
        return true
    }
    wait("completed answer missing from chat") {
        guard let window = mainWindow(), selected(), composer(in: appElement, text: "") != nil else { return false }
        return findElement(window) { label($0) == nonce || string($0, kAXValueAttribute) == nonce } != nil
    }
    print("PASS release live local model, small model warning, Chat turn, isolated history and reported token usage")
    finish(0)
}

if let liveModel { checkReleaseLive(liveModel) }

if surfacesOnly {
    checkLabels(in: appElement, name: "Main", required: [
        french("What should we work on?"), french("Send message"), french("Attach files"),
    ])
    checkDialogs()
    reportResults()
}

// New task so the welcome screen is visible.
key(45, flags: .maskCommand) // ⌘N
usleep(1_500_000)
let mainWindows = windows(appElement)
if let main = mainWindows.first {
    let result = collect(main, page: "Main")
    let required = [
        french("What should we work on?"),
        french("Send message"),
        french("Attach files"),
    ]
    let missing = required.filter { value in !result.labels.contains { $0.contains(value) } }
    if !missing.isEmpty {
        violations.append(Violation(page: "Main", message: "Missing French labels: \(missing.joined(separator: ", "))"))
    }
    print("MAIN french=\(result.localized) english=\(result.english) unlabeled=\(result.unlabeled)")
} else {
    violations.append(Violation(page: "Main", message: "No main window"))
}

// Menu bar titles and menu items.
func checkMenuBar() {
    guard let menuBar = children(appElement).first(where: { string($0, kAXRoleAttribute) == "AXMenuBar" }) else {
        violations.append(Violation(page: "Menu Bar", message: "No menu bar"))
        return
    }
    var localized = 0
    var english = 0
    var labels: [String] = []
    for item in children(menuBar).dropFirst() {
        let title = string(item, kAXTitleAttribute) ?? ""
        if isLocalized(title) { localized += 1 }
        if englishKeys.contains(title) {
            english += 1
            violations.append(Violation(page: "Menu Bar", message: "English menu title: \(title)"))
        }
        if !title.isEmpty { labels.append(title) }
        press(item)
        usleep(250_000)
        if let menu = findElement(item, matching: { string($0, kAXRoleAttribute) == "AXMenu" }) {
            for entry in findAllElements(menu, matching: { string($0, kAXRoleAttribute) == "AXMenuItem" }) {
                let name = string(entry, kAXTitleAttribute) ?? string(entry, kAXDescriptionAttribute) ?? ""
                if name.isEmpty { continue }
                labels.append(name)
                if isLocalized(name) { localized += 1 }
                if englishKeys.contains(name) {
                    english += 1
                    violations.append(Violation(page: "Menu Bar", message: "English menu item: \(name)"))
                }
            }
        }
        key(53, flags: [])
        usleep(150_000)
    }
    if localized < 3 {
        violations.append(Violation(page: "Menu Bar", message: "Too few French menu labels: \(localized)"))
    }
    print("MENUBAR french=\(localized) english=\(english) items=\(labels.count)")
}

checkMenuBar()

// Rename chat from the Chat menu.
if pressMenuItem(french("Rename chat…")) {
    usleep(800_000)
    checkSurface("Rename chat", required: [french("Rename chat"), french("Chat name")])
    dismissSheet()
} else {
    violations.append(Violation(page: "Rename chat", message: "Could not open from the Chat menu"))
}

// Delete chat confirmation from the Chat menu.
if pressMenuItem(french("Delete chat…")) {
    usleep(800_000)
    checkSurface("Delete chat", required: [
        french("Delete"),
        french("This removes the task and its messages. You can undo this with Edit > Undo."),
    ])
    dismissSheet()
} else {
    violations.append(Violation(page: "Delete chat", message: "Could not open from the Chat menu"))
}

// Sheets and panels outside Settings. These are held-out surfaces: the
// Settings traversal below does not reach them, and the source scan cannot
// prove that a sheet actually renders French at runtime.
func mainWindow() -> AXUIElement? {
    windows(appElement).first { window in
        let title = string(window, kAXTitleAttribute) ?? ""
        return !pageTitles.contains { normalized($0) == normalized(title) }
    }
}

func findElement(_ root: AXUIElement, _ depth: Int = 0, matching: (AXUIElement) -> Bool) -> AXUIElement? {
    guard depth < 60 else { return nil }
    if matching(root) { return root }
    for child in children(root) {
        if let found = findElement(child, depth + 1, matching: matching) { return found }
    }
    return nil
}

func press(_ element: AXUIElement) {
    AXUIElementPerformAction(element, kAXPressAction as CFString)
}

func button(_ title: String) -> AXUIElement? {
    guard let window = mainWindow() else { return nil }
    return findElement(window) { element in
        guard string(element, kAXRoleAttribute) == "AXButton" else { return false }
        let name = string(element, kAXTitleAttribute)
            ?? string(element, kAXDescriptionAttribute)
            ?? string(element, kAXHelpAttribute)
        return name.map { normalized($0) == normalized(title) } ?? false
    }
}

func dismissSheet() {
    for title in [french("Done"), french("Close")] {
        if let target = button(title) {
            press(target)
            usleep(700_000)
            return
        }
    }
    key(53, flags: []) // esc
    usleep(700_000)
}

func checkSurface(_ name: String, required: [String]) {
    guard let window = mainWindow() else {
        violations.append(Violation(page: name, message: "No main window for surface"))
        return
    }
    let result = collect(window, page: name)
    let missing = required.filter { value in !result.labels.contains { $0.contains(value) } }
    if !missing.isEmpty {
        violations.append(Violation(page: name, message: "Missing French labels: \(missing.joined(separator: ", "))"))
    }
    if result.localized < 3 {
        violations.append(Violation(page: name, message: "Too few French labels: \(result.localized)"))
    }
    print("SURFACE \(name) french=\(result.localized) english=\(result.english) unlabeled=\(result.unlabeled)")
}

func menuItem(matching title: String) -> (AXUIElement) -> Bool {
    return { element in
        guard string(element, kAXRoleAttribute) == "AXMenuItem" else { return false }
        let name = string(element, kAXTitleAttribute) ?? string(element, kAXDescriptionAttribute) ?? ""
        return normalized(name).contains(normalized(title))
    }
}

// Xcode, indexing and a local model may all be active on the test Mac.
// Wait for the specific fixture control instead of assuming a launch time.
func awaitControl(_ lookup: () -> AXUIElement?) -> AXUIElement? {
    let deadline = Date().addingTimeInterval(12)
    repeat {
        if let element = lookup() { return element }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    } while Date() < deadline
    return nil
}

func pressMenuItem(_ title: String) -> Bool {
    // Toolbar menus (the project menu owns New Worktree).
    if let window = mainWindow() {
        for menu in findAllElements(window, matching: { string($0, kAXRoleAttribute) == "AXMenuButton" }) {
            press(menu)
            usleep(450_000)
            if let item = findElement(appElement, matching: menuItem(matching: title)) {
                press(item)
                return true
            }
            key(53, flags: [])
            usleep(200_000)
        }
    }
    // Menu bar commands (Help lives here).
    guard let menuBar = children(appElement).first(where: { string($0, kAXRoleAttribute) == "AXMenuBar" }) else {
        return false
    }
    for barItem in children(menuBar) {
        press(barItem)
        usleep(350_000)
        if let item = findElement(appElement, matching: menuItem(matching: title)) {
            press(item)
            return true
        }
        key(53, flags: [])
        usleep(200_000)
    }
    return false
}

func findAllElements(_ root: AXUIElement, _ depth: Int = 0, matching: (AXUIElement) -> Bool) -> [AXUIElement] {
    guard depth < 60 else { return [] }
    var found: [AXUIElement] = matching(root) ? [root] : []
    for child in children(root) {
        found.append(contentsOf: findAllElements(child, depth + 1, matching: matching))
    }
    return found
}

func composer(in app: AXUIElement, text: String, focused: Bool = false) -> AXUIElement? {
    for window in windows(app) {
        if let field = findElement(window, matching: {
            guard ["AXTextField", "AXTextArea"].contains(string($0, kAXRoleAttribute) ?? ""),
                  (string($0, kAXValueAttribute) ?? "") == text else { return false }
            let isFocused = attr($0, kAXFocusedAttribute) as? Bool == true
            return (!focused || isFocused) &&
                (label($0) == french("Message") || string($0, "AXPlaceholderValue") == french("Ask a question or describe a change…") ||
                 string($0, kAXRoleAttribute) == "AXTextArea")
        }) { return field }
    }
    return nil
}

func checkBrowserImport() {
    let page = "Saved browser text"
    let previous = violations.count
    func fail(_ message: String) { violations.append(Violation(page: page, message: message)) }
    do {
        try BrowserCapture.save()
    } catch {
        fail("The bundled native host failed to save the fixture in the isolated home.")
        return
    }

    // The composer also has this action. Exercise the File command specifically.
    guard composer(in: appElement, text: "") != nil,
          let bar = children(appElement).first(where: { string($0, kAXRoleAttribute) == "AXMenuBar" }),
          let file = children(bar).first(where: { ["Fichier", "File"].contains(label($0) ?? "") }) else {
        fail("Missing empty composer or File menu")
        return
    }
    press(file)
    let command = french("Insert Saved Browser Text…")
    guard let item = awaitControl({ findElement(file, matching: menuItem(matching: command)) }) else {
        key(53, flags: [])
        fail("Missing File command \(command)")
        return
    }
    press(item)
    let add = french("Add to Draft")
    checkLabels(in: appElement, name: page, required: [
        french(page), BrowserCapture.title, french("Selection"), french("Page text"), add,
        french("Only the previewed text will be added to your draft. Review it before sending."),
        BrowserCapture.quote,
    ])
    guard violations.count == previous,
          let action = button(add), attr(action, kAXEnabledAttribute) as? Bool == true else {
        fail("Missing localized selection preview or enabled draft action")
        key(53, flags: [])
        return
    }
    press(action)
    guard awaitControl({
        guard button(add) == nil else { return nil }
        return composer(in: appElement, text: BrowserCapture.quote)
    }) != nil else {
        fail("Expected the hostname and quoted selection alone in the draft")
        return
    }
    // Give a mistakenly dispatched send time to replace the empty chat. Check
    // the live composer as well as durable messages and queued prompts.
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    guard composer(in: appElement, text: BrowserCapture.quote) != nil,
          let window = mainWindow(),
          findElement(window, matching: { label($0) == french("What should we work on?") }) != nil,
          let data = try? Data(contentsOf: fixtureHistory),
          let snapshot = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let sessions = snapshot["sessions"] as? [[String: Any]], !sessions.isEmpty,
          sessions.allSatisfy({ ($0["messages"] as? [Any])?.isEmpty == true && ($0["queue"] as? [Any])?.isEmpty == true }) else {
        fail("Expected an unsent browser draft and no messages or queued prompts")
        return
    }
    print("PASS bundled native host, File menu, selection preview and unsent draft")
}

checkBrowserImport()

// Quick Switcher (⌘K)
key(40, flags: .maskCommand)
usleep(900_000)
checkSurface("Quick Switcher", required: [
        french("New chat"), french("Review Changes"), french("Settings"),
    ])
dismissSheet()

// Help sheet through the Help menu.
if pressMenuItem(french("Talos Help")) {
    usleep(900_000)
    checkSurface("Help", required: [french("Getting started")])
    dismissSheet()
} else {
    violations.append(Violation(page: "Help", message: "Could not open from the Help menu"))
}

// Project browser (⌘⇧O)
key(31, flags: [.maskCommand, .maskShift])
usleep(1_200_000)
checkSurface("Project Browser", required: [french("New File")])
dismissSheet()

// Git panel (⌘⇧G)
key(5, flags: [.maskCommand, .maskShift])
usleep(1_000_000)
checkSurface("Git Panel", required: [french("Commit"), french("Refresh")])
// The fixture has no remote or changed files. Exercise the empty states
// without publishing anything or requesting a credential.
for (title, expected) in [("Diagnostics", "No changed files to check."),
                          ("Pull Request…", "No GitHub origin remote was found.")] {
    guard let control = button(french(title)) else {
        violations.append(Violation(page: title, message: "Missing Git panel control"))
        continue
    }
    press(control)
    usleep(500_000)
    checkLabels(in: appElement, name: title, required: [french(expected)])
    key(53, flags: [])
    usleep(500_000)
}
dismissSheet()

// Dialogs that have no normal UI trigger in a fresh launch. The app exposes a
// DEBUG-only TALOS_TEST_SURFACE seam for these deterministic checks.
func dismissElement(_ element: AXUIElement) {
    for title in [french("Skip"), french("Deny"), french("Cancel"), french("Close"), french("Done")] {
        if let target = findElement(element, matching: { candidate in
            guard string(candidate, kAXRoleAttribute) == "AXButton" else { return false }
            let name = string(candidate, kAXTitleAttribute)
                ?? string(candidate, kAXDescriptionAttribute)
                ?? string(candidate, kAXHelpAttribute)
            return name.map { normalized($0) == normalized(title) } ?? false
        }) {
            press(target)
            usleep(600_000)
            return
        }
    }
    key(53, flags: [])
    usleep(500_000)
}

func checkProjectFileSearch() {
    let page = "Project file search"
    let folder = workspace.appendingPathComponent("Probe", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try "first-fixture-data".write(to: folder.appendingPathComponent("x1.swift"), atomically: true, encoding: .utf8)
        try "second-fixture-data".write(to: folder.appendingPathComponent("x2.swift"), atomically: true, encoding: .utf8)
    } catch {
        violations.append(Violation(page: page, message: "Could not prepare sample files"))
        return
    }
    defer {
        terminateApp()
        try? FileManager.default.removeItem(at: folder)
    }
    guard let app = launchApp(surface: surfacesOnly ? "projectfiles" : nil),
          app.bundleIdentifier == bundleID, fixture?.processIdentifier == app.processIdentifier else {
        violations.append(Violation(page: page, message: "Missing isolated fixture"))
        return
    }
    let element = AXUIElementCreateApplication(app.processIdentifier)
    func waitFor(_ description: String, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            if condition() { return true }
        } while Date() < deadline
        violations.append(Violation(page: page, message: "Expected \(description)"))
        return false
    }

    func control(_ predicate: (AXUIElement) -> Bool) -> AXUIElement? {
        for window in windows(element) {
            if let found = findElement(window, matching: predicate) { return found }
        }
        return nil
    }

    func searchFocused() -> Bool {
        control {
            string($0, kAXRoleAttribute) == "AXTextField" &&
            (string($0, "AXIdentifier") == "project-file-search" ||
             string($0, "AXPlaceholderValue") == french("Find files by name or path")) &&
            attr($0, kAXFocusedAttribute) as? Bool == true
        } != nil
    }

    // The background pass must not activate a window or post any events.
    if !surfacesOnly {
        activateIfNeeded(app)
        guard waitFor("empty focused composer", { composer(in: element, text: "", focused: true) != nil }) else { return }
        key(7, flags: []) // x
        guard waitFor("existing draft", { composer(in: element, text: "x") != nil }) else { return }
        key(35, flags: .maskCommand) // ⌘P
    }
    checkLabels(in: element, name: page, required: [
        french("Find files by name or path"), french("Select a File"), french("Add Path to Chat"),
    ])
    guard !surfacesOnly, waitFor("focused file search", searchFocused) else { return }
    key(7, flags: []) // x
    guard waitFor("both matching paths", {
        control { label($0)?.contains("x1.swift") == true } != nil &&
        control { label($0)?.contains("x2.swift") == true } != nil
    }), waitFor("focused file search with results", searchFocused) else { return }
    key(125, flags: []) // ↓
    guard waitFor("file search focus after navigation", searchFocused) else { return }
    if control({ label($0)?.contains("fixture-data") == true }) != nil {
        violations.append(Violation(page: page, message: "A file was previewed before explicit selection"))
        return
    }
    key(36, flags: []) // Return previews only the highlighted file.
    guard waitFor("second file preview", { control { label($0) == "second-fixture-data" } != nil }) else { return }
    key(36, flags: .maskCommand) // ⌘Return
    guard waitFor("retained draft and only the relative path", { composer(in: element, text: "x \"Probe/x2.swift\"") != nil }) else { return }
    print("PASS project file search, keyboard preview and draft insertion")
}

func checkTranscriptFind(in element: AXUIElement) {
    let page = "Find in Chat"
    var pid: pid_t = 0
    guard !surfacesOnly, let fixture, fixture.bundleIdentifier == bundleID,
          AXUIElementGetPid(element, &pid) == .success, pid == fixture.processIdentifier,
          let window = windows(element).first(where: { window in
              findElement(window) { label($0)?.contains("let answer = 4") == true } != nil
          }) else {
        violations.append(Violation(page: page, message: "Missing synthetic transcript window"))
        return
    }

    func waitFor(_ description: String, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(4)
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            if condition() { return true }
        } while Date() < deadline
        violations.append(Violation(page: page, message: "Expected \(description)"))
        return false
    }

    func field() -> AXUIElement? {
        findElement(window) {
            string($0, kAXRoleAttribute) == "AXTextField" &&
                (string($0, "AXIdentifier") == "transcript-find" ||
                 string($0, "AXPlaceholderValue") == french("Find in chat"))
        }
    }

    func focused() -> Bool {
        guard let field = field() else { return false }
        return attr(field, kAXFocusedAttribute) as? Bool == true
    }

    func hasLabel(_ text: String) -> Bool {
        waitFor(text) { findElement(window) { label($0) == text } != nil }
    }

    // key() rechecks focus and targets only the process launched by this harness.
    key(3, flags: .maskCommand) // ⌘F
    guard waitFor("focused chat search field", focused) else { return }
    checkLabels(in: window, name: page, required: [
        french("Find Previous"), french("Find Next"), french("Close Find"),
    ])
    guard waitFor("focused chat search field", focused) else { return }
    key(21, flags: []) // 4 occurs in tool output, prose and a fenced code block.
    guard hasLabel("1 / 3") else { return }
    key(5, flags: .maskCommand) // ⌘G
    guard hasLabel("2 / 3") else { return }
    key(5, flags: [.maskCommand, .maskAlternate]) // ⌥⌘G
    guard hasLabel("1 / 3"), waitFor("search focus after navigation", focused) else { return }
    key(7, flags: []) // append x
    guard hasLabel(french("No matches")) else { return }
    key(53, flags: []) // Escape
    guard waitFor("closed chat search", { field() == nil }) else { return }
    print("PASS chat find, next, previous, no matches and Escape")
}

func checkModelWarning(in element: AXUIElement) {
    let page = "Small model in Chat"
    func buttonNamed(_ title: String) -> AXUIElement? {
        findElement(element) { string($0, kAXRoleAttribute) == "AXButton" && label($0) == french(title) }
    }
    guard let change = buttonNamed("Change model") else {
        violations.append(Violation(page: page, message: "Missing model change action"))
        return
    }
    press(change)
    guard awaitControl({ buttonNamed("Model Settings…") }) != nil else {
        violations.append(Violation(page: page, message: "Could not open picker"))
        return
    }
    key(53, flags: [])
    guard let dismiss = awaitControl({ buttonNamed("Dismiss model warning") }) else {
        violations.append(Violation(page: page, message: "Missing dismiss action"))
        return
    }
    press(dismiss)
    guard awaitControl({
        guard buttonNamed("Change model") == nil, buttonNamed("Dismiss model warning") == nil else { return nil }
        return windows(element).first
    }) != nil else {
        violations.append(Violation(page: page, message: "Dismissed warning still visible"))
        return
    }
    print("PASS small model warning opens picker and dismisses")
}

func checkHookedSurface(_ key: String, name: String, required: [String]) {
    guard let app = launchApp(surface: key) else {
        violations.append(Violation(page: name, message: "App launch failed"))
        return
    }
    if !surfacesOnly { activateIfNeeded(app) }
    let element = AXUIElementCreateApplication(app.processIdentifier)
    checkLabels(in: element, name: name, required: required)
    if !surfacesOnly {
        if key == "transcript" { checkTranscriptFind(in: element) }
        else if key == "smallmodel" { checkModelWarning(in: element) }
        else { dismissElement(element) }
    }
    terminateApp()
}

func checkLabels(in element: AXUIElement, name: String, required: [String]) {
    // Sheets arrive asynchronously. Only record violations on the settled
    // accessibility tree. Restrict the walk to this isolated app instance.
    let deadline = Date().addingTimeInterval(20)
    let previous = violations.count
    while true {
        violations.removeLast(violations.count - previous)
        let result = collect(element, page: name)
        let missing = required.filter { value in !result.labels.contains { $0.contains(value) } }
        if !missing.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            continue
        }
        if !missing.isEmpty {
            violations.append(Violation(page: name, message: "Missing French labels: \(missing.joined(separator: ", "))"))
        }
        if result.localized < 2 {
            violations.append(Violation(page: name, message: "Too few French labels: \(result.localized)"))
        }
        print("SURFACE \(name) french=\(result.localized) english=\(result.english) unlabeled=\(result.unlabeled)")
        return
    }
}

func activateIfNeeded(_ app: NSRunningApplication) {
    NSRunningApplication(processIdentifier: app.processIdentifier)?
        .activate(options: [.activateAllWindows])
}

if releaseSmoke {
    // This path drives the shipping controls with no DEBUG-only launch hooks.
    checkProjectFileSearch()
} else {
    checkDialogs()
}

// Restore the normal app for the Settings traversal.
guard let relaunched = launchApp() else {
    violations.append(Violation(page: "Settings", message: "Relaunch failed"))
    finish(1)
}
activateIfNeeded(relaunched)
appElement = AXUIElementCreateApplication(relaunched.processIdentifier)
guard awaitControl({
    guard let window = mainWindow() else { return nil }
    return findElement(window) { string($0, kAXRoleAttribute) == "AXMenuButton" }
}) != nil else {
    print("The isolated app did not expose its toolbar after relaunch.")
    finish(1)
}

// Worktree sheet through the project menu.
if pressMenuItem(french("New Worktree…")) {
    _ = awaitControl { button(french("Create Worktree")) }
    checkSurface("Worktree Sheet", required: [
        french("Worktree name"), french("Create Worktree"),
    ])
    dismissSheet()
} else {
    violations.append(Violation(page: "Worktree Sheet", message: "Could not open from the project menu"))
}

// Open Settings.
key(43, flags: .maskCommand) // ⌘,

func settingsWindow() -> AXUIElement? {
    windows(appElement).first { window in
        guard let title = string(window, kAXTitleAttribute) else { return false }
        let normalizedTitle = normalized(title)
        return pageTitles.contains { normalized($0) == normalizedTitle }
    }
}

guard let settings = awaitControl(settingsWindow),
      let settingsTitle = string(settings, kAXTitleAttribute) else {
    print("SETTINGS_WINDOW_NOT_FOUND")
    violations.append(Violation(page: "Settings", message: "Settings window not found"))
    for violation in violations { print("  [\(violation.page)] \(violation.message)") }
    finish(1)
}

for page in pageTitles {
    visited.removeAll()
    var foundRow: AXUIElement?
    func findRow(_ element: AXUIElement, _ depth: Int) {
        guard depth < 50, foundRow == nil else { return }
        let hash = CFHash(element)
        if visited.contains(hash) { return }
        visited.insert(hash)
        let text = string(element, kAXValueAttribute) ?? string(element, kAXTitleAttribute) ?? ""
        if normalized(text) == normalized(page) {
            var current: AXUIElement? = element
            for _ in 0..<8 {
                guard let node = current else { break }
                if string(node, kAXRoleAttribute) == "AXRow" {
                    foundRow = node
                    break
                }
                if let parent = attr(node, kAXParentAttribute) {
                    current = unsafeBitCast(parent, to: AXUIElement.self)
                } else { break }
            }
        }
        for child in children(element) { findRow(child, depth + 1) }
    }
    findRow(settings, 0)
    // SwiftUI can defer creating off-screen rows. Scroll only this
    // fixture's sidebar, then require the actual row and window title.
    if foundRow == nil,
       let sidebar = findElement(settings, matching: { node in
           let role = string(node, kAXRoleAttribute)
           return role == "AXOutline" || role == "AXTable"
       }) {
        var node = sidebar
        for _ in 0..<8 {
            if let scrollBar = attr(node, kAXVerticalScrollBarAttribute) {
                let bar = unsafeBitCast(scrollBar, to: AXUIElement.self)
                for position in [1.0, 0.5, 0.0] {
                    guard AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString,
                                                       position as CFNumber) == .success else { break }
                    usleep(350_000)
                    visited.removeAll()
                    findRow(settings, 0)
                    if foundRow != nil { break }
                }
                break
            }
            guard let parent = attr(node, kAXParentAttribute) else { break }
            node = unsafeBitCast(parent, to: AXUIElement.self)
        }
    }
    guard let row = foundRow else {
        violations.append(Violation(page: page, message: "Settings row not found"))
        continue
    }
    AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue)
    AXUIElementPerformAction(row, kAXPressAction as CFString)
    usleep(900_000)

    guard let current = settingsWindow() else {
        violations.append(Violation(page: page, message: "Settings window disappeared"))
        continue
    }
    let result = collect(current, page: page)
    let title = string(current, kAXTitleAttribute) ?? ""
    if normalized(title) != normalized(page) {
        violations.append(Violation(page: page, message: "Page did not switch (title: \(title))"))
    }
    if result.localized < 2 {
        violations.append(Violation(page: page, message: "Too few French labels: \(result.localized)"))
    }
    print("PAGE \(page) french=\(result.localized) english=\(result.english) unlabeled=\(result.unlabeled)")
}

print("SETTINGS_START_PAGE: \(settingsTitle)")
reportResults()
