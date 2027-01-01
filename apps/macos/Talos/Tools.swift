import Foundation
import ImageIO
import UniformTypeIdentifiers
import Darwin
import AppKit
import ApplicationServices
import CoreGraphics
import CoreFoundation
import Security
import TalosToolParser

/// Run-local only. Retain one signature, never the arguments or output.
/// Detect repeated reads with unchanged results, including short alternating
/// sequences. Only per-process hashes are kept. Polling jobs and actions
/// that can change external state must never be treated as static reads.
struct UnchangedReadTracker {
    private var recent: [Int] = []

    mutating func record(_ call: ToolCall, result: ToolResult) -> Bool {
        guard result.status == .succeeded,
              ["read_file", "list_files", "search_files", "search_codebase", "read_skill", "discover_tools"].contains(call.name) else {
            recent.removeAll(keepingCapacity: true)
            return false
        }
        var signature = Hasher()
        signature.combine(call.name)
        signature.combine(call.arguments)
        signature.combine(result.output)
        recent.append(signature.finalize())
        if recent.count > 12 { recent.removeFirst() }
        for period in 1...4 where recent.count >= period * 3 {
            let suffix = recent.suffix(period * 3)
            if suffix.dropFirst(period).elementsEqual(suffix.dropLast(period)) { return true }
        }
        return false
    }
}

struct ToolFailureTracker {
    private var previous: Int?
    private var count = 0

    mutating func record(_ call: ToolCall, result: ToolResult) -> Bool {
        guard result.status == .failed else {
            previous = nil
            count = 0
            return false
        }
        var signature = Hasher()
        signature.combine(call.name)
        signature.combine(call.arguments)
        signature.combine(result.output)
        let key = signature.finalize()
        count = previous == key ? count + 1 : 1
        previous = key
        return count >= 3
    }
}

extension ToolCall {
    /// Keep commands, URLs, typed input and file contents out of the activity label.
    var activityLabel: String? {
        let value: String?
        switch name {
        case "read_file", "write_file", "list_files", "view_image":
            value = string("path").map { URL(fileURLWithPath: $0).lastPathComponent }
        case "computer", "browser", "terminal", "lsp":
            value = string("action")?.replacingOccurrences(of: "_", with: " ")
        default: return nil
        }
        return value.map { String($0.prefix(80)) }
    }
}

struct ToolResult: Sendable {
    let status: ToolStatus
    let output: String
    var attachmentPath: String? = nil
    var fileWriteCheckpoint: FileWriteCheckpoint? = nil
    var patchCheckpoint: PatchCheckpoint? = nil
    var editChanges: EditHistory.Changes? = nil

    static func ok(_ output: String, attachment: String? = nil) -> ToolResult {
        ToolResult(status: .succeeded, output: output, attachmentPath: attachment)
    }

    static func fail(_ output: String) -> ToolResult {
        ToolResult(status: .failed, output: output)
    }

    static func denied(_ output: String) -> ToolResult {
        ToolResult(status: .denied, output: output)
    }
}

struct ToolContext: Sendable {
    let workspace: String
    let sandbox: SandboxMode
    let network: Bool
    let enabledShell: Bool
    let enabledFileEdits: Bool
    let enabledComputerUse: Bool
    let enabledWeb: Bool
    let enabledBrowser: Bool
    let enabledPlan: Bool
    let skills: [Skill]
    let mcpTools: [MCPTool]
    var readOnly = false
    var trackFileWrites = false
    var allowNestedAgents = false
    var cdpEndpoint = "http://127.0.0.1:9222"
    var workspaceOnly = false
    var enabledLSP = true
    var enabledSemanticIndex = true
    let maxOutputCharacters = 30_000
}

/// Keep the common prompt small. Discovery reads only the connected catalog,
/// never contacts a server and grants no permission to invoke the result.
enum ToolDiscovery {
    static func prompt(_ tools: [MCPTool]) -> String {
        guard !tools.isEmpty else { return "" }
        var lines = [
            "Connected MCP tools (\(tools.count)). Search before assuming a capability is unavailable.",
            #"- discover_tools: {"query":"keyword","offset":0} Search names and descriptions. Empty query lists all. Use {"name":"exact_tool_name","offset":0} to read the full argument schema in pages. Invoke the returned name normally."#
        ]
        var remaining = 3000
        for tool in tools {
            let item = "- \(tool.toolName): \(tool.promptDescription)"
            guard item.utf8.count <= remaining else {
                let servers = Set(tools.map(\.serverName)).sorted().joined(separator: ", ")
                lines.append("Servers include: " + servers.prefix(480))
                break
            }
            lines.append(item)
            remaining -= item.utf8.count
        }
        return lines.joined(separator: "\n")
    }

    static func lookup(_ call: ToolCall, in tools: [MCPTool]) -> ToolResult {
        let offset = call.int("offset") ?? 0
        guard offset >= 0 else { return .fail("Use a nonnegative offset.") }
        if let name = call.string("name"), !name.isEmpty {
            let matches = tools.filter { $0.toolName == name }
            guard matches.count == 1, let tool = matches.first else {
                return .fail("No unique tool matches that name. Search again or check connected servers.")
            }
            let detail = "\(name)\n\(tool.description)\nArguments: \(tool.inputSchema)"
            guard offset < detail.count else { return .fail("Offset exceeds tool details.") }
            let page = detail.dropFirst(offset).prefix(4000)
            let next = offset + page.count
            return .ok(String(page) + (next < detail.count ? "\nNext offset: \(next)" : ""))
        }
        let terms = (call.string("query") ?? "").lowercased().split(whereSeparator: \.isWhitespace)
        let matches = tools.filter { tool in
            guard !terms.isEmpty else { return true }
            let text = (tool.toolName + " " + tool.description).lowercased()
            return terms.allSatisfy { text.contains($0) }
        }.sorted { $0.toolName < $1.toolName }
        guard offset < matches.count else { return .ok("No more matching tools.") }
        let page = matches.dropFirst(offset).prefix(10)
        var lines = page.map { "\($0.toolName): \($0.description.prefix(160))" }
        let next = offset + page.count
        if next < matches.count { lines.append("Next offset: \(next)") }
        return .ok(lines.joined(separator: "\n"))
    }
}

enum ToolPrompt {
    static func system(context: ToolContext, nativeFiles: Bool = false) -> String {
        var lines = [
            "Answer directly when the request needs no external action or information. Do not run tools to repeat an answer.",
            "Use tools when you need to inspect files, run commands, edit code, search the web, make a plan, or control the desktop.",
            "To call a tool, emit a fenced JSON block. Example format (replace the name and arguments for the task):",
            "```tool",
            context.enabledFileEdits && !context.readOnly
                ? #"{"name":"read_file","arguments":{"path":"README.md"}}"#
                : #"{"name":"tool_name","arguments":{}}"#,
            "```",
            "The object must always include a non-empty \"name\" field; a call without it cannot run.",
            "When native functions are advertised, you may use them instead. Never mix native calls and fenced calls in one reply. Do not emit XML tags or DSML.",
            "Put each call in its own fenced block. The app runs every block in order and sends a message beginning with \"Tool result\" for each. Then continue.",
            "Never invent or predict tool output. If a tool fails, read the error and adjust.",
            "Do not claim an action happened unless a tool result confirms it. When the task is complete, answer normally without a tool block.",
            "",
            "Workspace: \(context.workspace)",
            "Sandbox: \(context.sandbox.title). Network: \(context.network ? "enabled" : "disabled").",
            "All listed tools work with every model; the app executes them.",
            "",
            "Available tools:",
        ]
        if context.enabledShell && !context.readOnly {
            lines.append("- shell: {\"command\":\"...\",\"timeout_seconds\":30} Run a zsh command in the workspace.")
            lines.append("- background_task: {\"action\":\"start\"|\"list\"|\"read\"|\"stop\", \"command\":\"...\", \"id\":\"...\", \"timeout_seconds\":3600} Start a tracked background zsh command, or inspect/stop one in this workspace. Returns a job ID immediately. Output is bounded and history persists; running commands stop on app exit.")
            lines.append("- terminal: {\"action\":\"run\"|\"send\"|\"read\"|\"interrupt\"|\"close\", ...} Use a persistent interactive zsh session. run takes command and timeout_seconds and keeps cwd, environment, and shell state between calls; send writes raw input for REPLs; read returns unread output; interrupt sends Ctrl-C; close ends the session.")
        }
        if context.enabledFileEdits {
            let writable = !context.readOnly && context.sandbox != .readOnly
            if nativeFiles {
                lines.append("Use native read_file, list_files and search_files for workspace text. Listings and searches respect Git ignores.")
                if writable {
                    lines.append("Use native write_file with a unique old_text for a partial edit, or apply_patch for unified diffs.")
                }
            } else {
                lines.append("- read_file: {\"path\":\"...\",\"start_line\":1,\"end_line\":200} Read text. For long lines use the returned start_line and start_byte (1-based UTF-8 offset in that line).")
                lines.append("- list_files: {\"path\":\".\",\"depth\":2,\"limit\":200} List workspace files. Directory listings and text searches respect Git ignores inside repositories.")
                lines.append("- search_files: {\"query\":\"...\",\"path\":\".\",\"glob\":\"*.swift\",\"limit\":100} Search text files using a basic regular expression. Set literal=true for exact text or ignore_case=true to ignore case.")
                if writable {
                    lines.append("- write_file: {\"path\":\"...\",\"content\":\"...\"} Write an entire text file. Add \"old_text\":\"exact existing snippet\" to replace only that unique match with content in a workspace file up to 256 KiB. Include sufficient context for a unique match.")
                    lines.append("- apply_patch: {\"patch\":\"...\"} Apply a unified diff inside the workspace.")
                }
            }
            if writable {
                lines.append("- create_document: {\"path\":\"notes/plan.md\",\"content\":\"...\",\"format\":\"md\"} Create a document from scratch (md, txt, html, csv, json, rtf, docx).")
            }
            lines.append("- view_image: {\"path\":\"...\"} Attach an image or PDF from disk for viewing.")
        }
        if context.enabledComputerUse {
            lines.append("- computer: {\"action\":\"screenshot\"|\"frontmost_app\"|\"list_windows\"|\"move\"|\"click\"|\"drag\"|\"type\"|\"key\"|\"scroll\"|\"activate_app\"|\"open_url\", ...} Control the Mac. Screenshot takes display and optionally region_x, region_y, region_width, region_height in global desktop points. Use a tight region for small controls. Use integer coordinates and dimensions. Move/click/drag take x,y, drag also takes end_x,end_y and optional duration_ms. Click accepts click_count from 1 to 3. Supply capture_id to interpret points as pixels from that screenshot. Click/drag accept left, right, or middle button and modifiers (e.g. shift+alt). Scroll takes dx,dy and optional x,y. Always specify expected_app (name or bundle ID) for key and type. For keyboard input use {\"action\":\"key\",\"key\":\"cmd+shift+p\",\"expected_app\":\"bundle ID\"} or {\"action\":\"type\",\"text\":\"...\",\"expected_app\":\"bundle ID\"}. Activate the intended app first and wait for confirmation.")
        }
        if context.enabledWeb && context.network {
            lines.append("- web_fetch: {\"url\":\"https://...\"} Fetch a page as text.")
            lines.append("- web_search: {\"query\":\"...\"} Search the web.")
        }
        if context.enabledBrowser {
            let inputActions = context.enabledComputerUse ? "|\"key\"|\"scroll\"|\"back\"|\"forward\"|\"reload\"" : ""
            let inputHelp = context.enabledComputerUse
                ? " Key takes key. Scroll takes dx,dy. Activate the intended browser before requesting keyboard input or scrolling." : ""
            lines.append("- browser: {\"action\":\"read\"|\"click\"|\"type\"|\"navigate\"|\"screenshot\"\(inputActions), ...} Control a supported browser window. Run read before click/type. Pass expected_url to read when the intended URL is known. Read returns page text, indexed elements, and a snapshot ID. Click takes index and snapshot_id; type also takes text. Navigate takes url; screenshot includes OCR text when available.\(inputHelp)")
            lines.append("- browser_cdp: {\"action\":\"status\"|\"read\"|\"navigate\"|\"eval\"|\"click\"|\"type\"|\"screenshot\", ...} Control Chrome through the DevTools Protocol when Chrome runs with --remote-debugging-port. Pass expected_url to target exactly one current page. read returns page text and selectors; click takes selector or text; type takes selector and text; eval takes a JavaScript expression; navigate takes url.")
        }
        if context.enabledFileEdits && context.enabledSemanticIndex {
            lines.append("- search_codebase: {\"query\":\"...\",\"limit\":8,\"path\":\".\"} Semantic search over the workspace using on-device embeddings. Use it to find concepts when you do not know the file or exact identifier; use search_files for exact strings. action \"related\" with a file path finds likely dependencies and callers; action \"status\" reports the index; action \"rebuild\" refreshes it.")
        }
        if context.enabledFileEdits && context.enabledLSP {
            let reads = "- lsp: {\"action\":\"diagnostics\",\"path\":\".\"} Run a language server. Actions: diagnostics (file or directory), symbols (file), code_actions (file, line, character)"
            let edits = ", apply_code_action (file, line, character, title), format (file). Use diagnostics after edits to check for errors. Use code_actions at a diagnostic position to find fixes and refactors, then apply_code_action."
            lines.append(reads + (context.readOnly || context.sandbox == .readOnly ? "." : edits))
        }
        if context.enabledPlan {
            lines.append("- update_plan: {\"steps\":[{\"title\":\"...\",\"status\":\"pending\"|\"in_progress\"|\"completed\"}]} Replace the task plan.")
        }
        if !context.readOnly {
            lines.append("- remember: {\"text\":\"...\"} Save a durable user preference or fact for future tasks.")
            lines.append("- update_goal: {\"text\":\"...\",\"status\":\"active\"|\"completed\"|\"remove\"} Create, complete, or remove a durable goal.")
        }
        if !context.readOnly || context.allowNestedAgents {
            lines.append("- subagent: {\"task\":\"...\",\"label\":\"...\",\"max_steps\":8} Delegate focused research to a fresh read-only context. It returns a report with the files and facts it found. Nested delegation is allowed up to two levels. Use it for broad exploration, reviews, or questions that would clutter this conversation.")
        }
        if !context.readOnly {
            lines.append("- fanout: {\"tasks\":[{\"task\":\"...\",\"label\":\"...\"}],\"max_concurrency\":3,\"max_steps\":6} Run independent read-only research tasks in parallel and return one report per task. Optional after arrays list earlier task numbers (starting at 1) that must succeed first. Reports stay isolated.")
        }
        let skills = context.skills.filter(\.modelInvocable)
        if !skills.isEmpty {
            lines.append("")
            lines.append("Skills (load the full instructions before applying one):")
            let groups = Dictionary(grouping: skills, by: { $0.name.lowercased() })
            for skill in skills {
                let detail = skill.description.isEmpty ? skill.name : "\(skill.name): \(skill.description)"
                let selector = groups[skill.name.lowercased()]?.count == 1 ? "" : " (use id: \(skill.id))"
                lines.append("- \(detail)\(selector)")
            }
            lines.append("- read_skill: {\"name\":\"...\"} Load a skill's full instructions.")
        }
        if !context.readOnly, !context.mcpTools.isEmpty {
            lines.append(ToolDiscovery.prompt(context.mcpTools))
        }
        if context.enabledFileEdits && !context.readOnly {
            lines.append("When asked to read a workspace file, first call read_file with its actual relative path. Wait for the application's result before answering. Never infer that a file is missing or inaccessible without checking.")
        }
        return lines.joined(separator: "\n")
    }
}

enum ToolPermission {
    static let signingTeam: String? = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var details: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &details) == errSecSuccess,
              let values = details as? [String: Any] else { return nil }
        return values[kSecCodeInfoTeamIdentifier as String] as? String
    }()

    static var accessibility: Bool {
        AXIsProcessTrusted()
    }

    static var screenRecording: Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct DesktopApprovalFocus: Sendable {
    let processID: pid_t
    let launchDate: Date?

    enum Decision: Equatable {
        case proceed, restore, refuse
    }

    @MainActor
    static func capture(for call: ToolCall) -> Self? {
        guard call.requiresKeyboardTarget || (call.name == "browser" && call.string("action") == "scroll"),
              let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              matchesTarget(call, bundleID: front.bundleIdentifier, name: front.localizedName) else { return nil }
        return Self(processID: front.processIdentifier, launchDate: front.launchDate)
    }

    static func matchesTarget(_ call: ToolCall, bundleID: String?, name: String?) -> Bool {
        if call.name == "browser" {
            guard let bundleID, BrowserController.browserBundleIDs.contains(bundleID) else { return false }
            if call.arguments["expected_app"] == nil { return true }
        }
        guard let expected = call.string("expected_app"), !expected.isEmpty else { return false }
        return bundleID == expected || name == expected
    }

    func decision(foreground: pid_t?, talos: pid_t, targetLaunchDate: Date?) -> Decision {
        guard let launchDate, targetLaunchDate == launchDate else { return .refuse }
        if foreground == processID { return .proceed }
        return foreground == talos ? .restore : .refuse
    }

    @MainActor
    func prepareForInput() async throws -> Bool {
        guard let target = NSRunningApplication(processIdentifier: processID),
              !target.isTerminated else { return false }
        let workspace = NSWorkspace.shared
        // Dismissing an approval sheet can briefly leave no active process.
        // Wait for a known owner, never reactivate over a third app.
        for _ in 0..<6 {
            if workspace.frontmostApplication != nil { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        guard !target.isTerminated else { return false }
        switch decision(foreground: workspace.frontmostApplication?.processIdentifier,
                        talos: ProcessInfo.processInfo.processIdentifier,
                        targetLaunchDate: target.launchDate) {
        case .proceed: return true
        case .refuse: return false
        case .restore:
            return try await target.activateAndConfirmForeground(
                reopenIfNeeded: true, onlyFrom: ProcessInfo.processInfo.processIdentifier
            )
        }
    }
}

/// Supply text on demand. A posted shortcut can sit in another application's
/// event queue long after the tool is cancelled or the main thread is busy.
private final class PasteText: NSObject, NSPasteboardItemDataProvider {
    private let text: String
    private let lock = NSLock()
    private var supplied = false

    init(_ text: String) {
        self.text = text
    }

    var wasRead: Bool { lock.withLock { supplied } }

    func pasteboard(_: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if type == .string, item.setString(text, forType: type) {
            lock.withLock { supplied = true }
        }
    }
}

@MainActor
enum DesktopPaste {
    private static var busy = false

    /// The desktop and browser tools share the same clipboard. An overlapping
    /// write could supply the wrong text to either destination.
    static func send(_ text: String, on board: NSPasteboard, dispatch: () -> Bool) async -> ToolResult {
        guard !busy else { return .fail("Another paste is in progress. Check the target before trying again.") }
        busy = true
        defer { busy = false }
        let snapshot = board.changeCount
        var previous: [NSPasteboardItem] = []
        for item in board.pasteboardItems ?? [] {
            let copy = NSPasteboardItem()
            for type in item.types {
                guard let data = item.data(forType: type), copy.setData(data, forType: type) else {
                    return .fail("Could not preserve the clipboard. No text was sent.")
                }
            }
            previous.append(copy)
        }
        let provider = PasteText(text)
        let item = NSPasteboardItem()
        guard item.setDataProvider(provider, forTypes: [.string]), !Task.isCancelled, board.changeCount == snapshot else {
            return .fail("Typing cancelled or the clipboard changed. No text was sent.")
        }
        let ownChange = board.clearContents()
        defer {
            // A user copy during a paste always takes precedence.
            if board.changeCount == ownChange {
                board.clearContents()
                if !previous.isEmpty { board.writeObjects(previous) }
            }
        }
        guard board.writeObjects([item]), board.changeCount == ownChange, !Task.isCancelled, dispatch() else {
            return .fail("Could not prepare the clipboard or confirm the approved app. No paste was sent.")
        }

        // Do not let task cancellation cut the wait short. After a read, give
        // AppKit time to hand back the promised representation before restoring.
        let deadline = ContinuousClock.now + .seconds(3)
        while !provider.wasRead, board.changeCount == ownChange, ContinuousClock.now < deadline {
            await pause(milliseconds: 25)
        }
        if provider.wasRead { await pause(milliseconds: 100) }
        if Task.isCancelled { return .fail("Typing cancelled after paste was dispatched.") }
        guard board.changeCount == ownChange, provider.wasRead else {
            return .fail("Paste was dispatched but could not be confirmed. Check the target before trying again.")
        }
        return .ok("Supplied \(text.count) characters for paste. Check the target to verify the result.")
    }

    private static func pause(milliseconds: Int) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(milliseconds)) { continuation.resume() }
        }
    }
}

struct ToolRunner: Sendable {
    let context: ToolContext
    // Allow isolated runs without loading the user's job history or cache.
    var backgroundCommands: BackgroundCommands?
    var semanticIndex: SemanticIndex?
    var webSession: URLSession?
    var browserController: BrowserController?
    // A cooperating editor can use a private named pasteboard. This is never
    // supplied by a model or exposed as a tool argument.
    var inputPasteboardName: NSPasteboard.Name? = nil

    static func requiresApproval(_ call: ToolCall) -> Bool {
        switch call.name {
        case "shell", "terminal", "write_file", "create_document", "apply_patch", "implement_parallel":
            return true
        case "background_task":
            return !["list", "read"].contains(call.string("action") ?? "")
        case "computer":
            let action = call.string("action") ?? ""
            return !["screenshot", "frontmost_app", "list_windows"].contains(action)
        case "browser":
            let action = call.string("action") ?? ""
            return !["read", "screenshot"].contains(action)
        case "browser_cdp":
            let action = call.string("action") ?? ""
            return !["read", "screenshot", "status"].contains(action)
        case "lsp":
            let action = call.string("action") ?? ""
            return ["apply_code_action", "apply", "format"].contains(action.lowercased())
        default:
            // Plugin tools may mutate external services; absent trusted
            // read-only metadata, require the normal approval boundary.
            return call.name.hasPrefix("mcp__")
        }
    }

    func run(_ call: ToolCall, desktopApprovalFocus: DesktopApprovalFocus? = nil) async -> ToolResult {
        if context.readOnly && Self.requiresApproval(call) {
            return .denied("This research task is read-only.")
        }
        if ["path", "file"].contains(where: { call.string($0)?.contains("\0") == true }) {
            return .fail("File paths must not contain null bytes.")
        }
        // The prompt only advertises enabled tools, but any model can still
        // send a call by name. Apply the same scope to parent and child runs.
        switch call.name {
        case "read_file", "list_files", "search_files", "view_image", "lsp", "search_codebase":
            guard context.enabledFileEdits else { return .denied("File reads and edits are disabled in Settings.") }
            if context.readOnly || context.workspaceOnly {
                let path = call.string("path") ?? call.string("file") ?? "."
                guard WorkspacePath.contains(resolve(path), in: workspaceURL) else {
                    return .denied("This task can only read its own workspace.")
                }
            }
        default: break
        }
        switch call.name {
        case "background_task":
            return await runBackgroundTask(call)
        case "shell":
            return await runShell(call)
        case "read_file":
            return readFile(call)
        case "list_files":
            return await listFiles(call)
        case "write_file":
            return writeFile(call)
        case "create_document":
            return await createDocument(call)
        case "search_files":
            return await searchFiles(call)
        case "discover_tools":
            guard !context.readOnly else { return .denied("MCP is unavailable in read-only tasks.") }
            return ToolDiscovery.lookup(call, in: context.mcpTools)
        case "read_skill":
            return readSkill(call)
        case "view_image":
            return viewImage(call)
        case "apply_patch":
            return await applyPatch(call)
        case "computer":
            return await runComputer(call, approvalFocus: desktopApprovalFocus)
        case "web_fetch":
            return await webFetch(call)
        case "web_search":
            return await webSearch(call)
        case "browser":
            return await runBrowser(call, approvalFocus: desktopApprovalFocus)
        case "browser_cdp":
            return await runBrowserCDP(call)
        case "terminal":
            return await runTerminal(call)
        case "search_codebase":
            return await runSearchCodebase(call)
        case "lsp":
            return await runLSP(call)
        default:
            return .fail("Unknown tool '\(call.name)'.")
        }
    }

    private var workspaceURL: URL {
        URL(fileURLWithPath: context.workspace, isDirectory: true).standardizedFileURL
    }

    private func runBackgroundTask(_ call: ToolCall) async -> ToolResult {
        guard context.enabledShell else { return .fail("Shell is disabled in Settings.") }
        let action = call.string("action") ?? "list"
        let store = backgroundCommands ?? .shared
        switch action {
        case "start":
            guard !context.readOnly, let command = call.string("command") else { return .denied("A writable task and a command are required.") }
            do {
                let commandLine = shellCommand("/bin/zsh", ["-lc", command])
                let job = try await store.start(command: command, workspace: context.workspace, executable: commandLine.0,
                    arguments: commandLine.1, profile: nil, timeout: Double(call.int("timeout_seconds") ?? 3600))
                return .ok("Background task \(job.id.uuidString) started. Use background_task read/list to inspect output. Working directory: \(job.workspace).")
            } catch {
                return .fail(error.localizedDescription)
            }
        case "list":
            let jobs = await store.list(workspace: context.workspace)
            return .ok(jobs.isEmpty ? "No background tasks in this workspace." : jobs.map { "\($0.id.uuidString) | \($0.status.rawValue) | \($0.command.prefix(200))" }.joined(separator: "\n"))
        case "read", "stop":
            guard let raw = call.string("id"), let id = UUID(uuidString: raw),
                  let job = await store.get(id, workspace: context.workspace) else { return .fail("Background task not found in this workspace.") }
            if action == "stop" {
                let stopped = await store.stop(id, workspace: context.workspace)
                return stopped ? .ok("Stop requested for \(id.uuidString).") : .fail("This background task has already ended.")
            }
            return .ok("Task \(id.uuidString): \(job.status.rawValue), exit: \(job.exitCode.map(String.init) ?? "pending")\n" + String(job.output.suffix(context.maxOutputCharacters)))
        default: return .fail("Use background_task start, list, read, or stop.")
        }
    }

    private func runShell(_ call: ToolCall) async -> ToolResult {
        guard context.enabledShell, !context.readOnly else { return .fail("Shell is disabled in Settings.") }
        guard let command = call.string("command"), !command.isEmpty else {
            return .fail("shell requires a command.")
        }
        let timeout = min(max(call.int("timeout_seconds") ?? 30, 1), 120)
        let result = await runProcess(
            "/bin/zsh",
            ["-lc", command],
            directory: workspaceURL,
            timeout: TimeInterval(timeout)
        )
        if result.timedOut {
            return .fail("Command timed out after \(timeout)s.\n\(result.text)")
        }
        let status: ToolStatus = result.code == 0 ? .succeeded : .failed
        return ToolResult(status: status, output: "exit \(result.code)\n\n\(result.text)")
    }

    private func readFile(_ call: ToolCall) -> ToolResult {
        guard let path = call.string("path"), !path.isEmpty else {
            return .fail("read_file requires a path.")
        }
        let url = resolve(path)
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return .fail("Could not read \(url.path).") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var values = stat()
        guard fstat(fd, &values) == 0, values.st_mode & S_IFMT == S_IFREG else {
            return .fail("Could not read \(url.path) as a regular file.")
        }
        guard values.st_size <= 2_000_000 else {
            return .fail("File is larger than 2 MB.")
        }
        let data: Data
        do { data = try handle.read(upToCount: 2_000_001) ?? Data() }
        catch { return .fail("Could not read \(url.path).") }
        guard data.count <= 2_000_000 else {
            return .fail("File is larger than 2 MB.")
        }
        guard !data.contains(0), let content = String(data: data, encoding: .utf8) else {
            return .fail("File is not UTF-8 text.")
        }
        let guidance = ProjectInstructions.nested(in: url.resolvingSymlinksInPath().deletingLastPathComponent(),
                                                  workspace: workspaceURL)
        // Count line breaks without materializing one String per line. A
        // 2 MB newline-only file previously allocated millions of elements.
        let bytes = content.utf8
        let total = bytes.reduce(into: bytes.last == 10 || bytes.isEmpty ? 0 : 1) {
            if $1 == 10 { $0 += 1 }
        }
        for key in ["start_line", "end_line", "start_byte"] where call.arguments[key] != nil {
            guard let value = call.int(key), value > 0 else { return .fail("\(key) must be a positive integer.") }
            if case .number(let raw) = call.arguments[key], Int(exactly: raw) == nil {
                return .fail("\(key) must be a positive integer.")
            }
        }
        let byte = call.int("start_byte") ?? 1
        if total == 0 {
            guard byte == 1 else { return .fail("The file is empty.") }
            return .ok("\(url.path) (0 lines)" + guidance, attachment: url.path)
        }
        let start = call.int("start_line") ?? 1
        guard (1...total).contains(start) else {
            return .fail("start_line must be between 1 and \(total).")
        }
        let end = min(call.int("end_line") ?? start + 199, total)
        guard end >= start else { return .fail("end_line must be at least start_line.") }
        var output = "\(url.path) (\(total) lines)"
        let budget = context.maxOutputCharacters - guidance.count - 100
        var line = 1
        var cursor = bytes.startIndex
        while cursor < bytes.endIndex && line <= end {
            let next = bytes[cursor...].firstIndex(of: 10) ?? bytes.endIndex
            if line >= start {
                var value = bytes[cursor..<next]
                if next < bytes.endIndex && value.last == 13 { value = value.dropLast() }
                if line == start, byte > 1 {
                    guard byte <= value.count else { return .fail("start_byte exceeds the line length.") }
                    value = value.dropFirst(byte - 1)
                    guard let first = value.first, first & 0xc0 != 0x80 else {
                        return .fail("start_byte falls inside a UTF-8 character.")
                    }
                }
                let prefix = "\n\(line)| "
                let remaining = budget - output.utf8.count - prefix.utf8.count
                if value.count > remaining {
                    if line == start && remaining > 0 {
                        var take = remaining
                        while take > 0 && value[value.index(value.startIndex, offsetBy: take)] & 0xc0 == 0x80 {
                            take -= 1
                        }
                        output += prefix + String(decoding: value.prefix(take), as: UTF8.self)
                        output += "\n… line truncated. Continue with start_line=\(line), start_byte=\(byte + take)."
                    } else {
                        output += "\n… output truncated. Continue with start_line=\(line)."
                    }
                    break
                }
                output += prefix + String(decoding: value, as: UTF8.self)
            }
            if next == bytes.endIndex { break }
            cursor = bytes.index(after: next)
            line += 1
        }
        return .ok(output + guidance, attachment: url.path)
    }

    private func listFiles(_ call: ToolCall) async -> ToolResult {
        let relativePath = call.string("path") ?? "."
        let root = resolve(relativePath)
        let depth = min(max(call.int("depth") ?? 2, 1), 5)
        let limit = min(max(call.int("limit") ?? 200, 1), 1000)
        guard WorkspacePath.isAvailable(root) else { return .fail("Could not list \(root.path).") }

        // Ask Git once, including nested rules, info/exclude, worktrees and
        // tracked exceptions. Do not walk an ignored tree to filter it later.
        var ignored = Set<String>()
        if Self.hasRepository(at: root) {
            let args = Self.gitOptions + ["ls-files", "-z", "--others", "--ignored",
                                         "--exclude-standard", "--directory", "--", "."]
            let result = await runProcess("/usr/bin/git", args, directory: root, timeout: 15)
            guard result.code == 0, result.text.isEmpty || result.text.last == "\0" else {
                return .fail("Could not determine Git ignores for this directory. Try a narrower path.")
            }
            ignored = Set(result.text.split(separator: "\0").map { String($0) })
            if ignored.contains("./") { return .ok("Directory ignored by Git.") }
        }
        return directoryListing(root: root, depth: depth, limit: limit, ignored: ignored)
    }

    private func directoryListing(root: URL, depth: Int, limit: Int, ignored: Set<String>) -> ToolResult {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsPackageDescendants]
        ) else {
            return .fail("Could not list \(root.path).")
        }

        var entries: [String] = []
        var remaining = context.maxOutputCharacters - 100
        var truncated = false
        for case let url as URL in enumerator {
            if Task.isCancelled { return .fail("Cancelled.") }
            if Self.ignoredDirectories.contains(url.lastPathComponent) || url.lastPathComponent == ".DS_Store" {
                enumerator.skipDescendants()
                continue
            }
            let relative = url.pathComponents.suffix(enumerator.level).joined(separator: "/")
            if ignored.contains(relative) || ignored.contains(relative + "/") {
                enumerator.skipDescendants()
                continue
            }
            guard entries.count < limit else { truncated = true; break }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true {
                if enumerator.level >= depth { enumerator.skipDescendants() }
                entries.append(relative + "/")
            } else {
                let size = values?.fileSize.map { " (\($0) bytes)" } ?? ""
                entries.append(relative + size)
            }
            remaining -= (entries.last?.utf8.count ?? 0) + 1
            if remaining < 0 { entries.removeLast(); truncated = true; break }
        }
        let notice = truncated ? "\n… listing truncated. Narrow the path or increase limit." : ""
        return .ok(truncate(entries.sorted().joined(separator: "\n") + notice
            + ProjectInstructions.nested(in: root, workspace: workspaceURL)))
    }

    private func writeFile(_ call: ToolCall) -> ToolResult {
        guard context.enabledFileEdits, !context.readOnly else { return .fail("File editing is disabled in Settings.") }
        guard call.arguments.keys.allSatisfy({ ["path", "content", "old_text"].contains($0) }) else {
            return .fail("write_file accepts only path, content, and optional old_text. No file was written.")
        }
        guard let path = call.string("path"), !path.isEmpty, let content = call.string("content") else {
            return .fail("write_file requires path and content.")
        }
        let url = resolve(path)
        do {
            try ensureWriteAllowed(url)
            // Atomic replacement would remove a symlink rather than update
            // the file that the agent inspected through it.
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                return .fail("Refusing to replace a symbolic link. Inspect its target and use the target path explicitly.")
            }
            if call.arguments["old_text"] != nil {
                guard let old = call.string("old_text"), !old.isEmpty else {
                    return .fail("old_text must be a nonempty string. No file was written.")
                }
                let edit = try EditHistory.TextEdit(file: url, in: workspaceURL)
                let needle = Data(old.utf8)
                guard let range = edit.bytes.range(of: needle) else {
                    return .fail("old_text does not match the current file. Read it again before retrying.")
                }
                guard edit.bytes.range(of: needle, options: .backwards) == range else {
                    return .fail("old_text matches more than once. Include more surrounding text.")
                }
                var data = edit.bytes
                data.replaceSubrange(range, with: content.utf8)
                guard data != edit.bytes else { return .fail("Replacement would leave the file unchanged.") }
                let checkpoint = context.trackFileWrites ? FileWriteCheckpoint.capture(file: url, root: workspaceURL, written: data) : nil
                try edit.commit(data)
                var result = ToolResult.ok("Replaced one match in \(url.path).", attachment: url.path)
                result.fileWriteCheckpoint = checkpoint
                let verified = try edit.capture.verifyWrite(in: workspaceURL, written: data)
                if context.trackFileWrites { result.editChanges = verified }
                return result
            }
            let data = Data(content.utf8)
            let capture = EditHistory.prepare(file: url, in: workspaceURL)
            let checkpoint = context.trackFileWrites ? FileWriteCheckpoint.capture(file: url, root: workspaceURL, written: data) : nil
            try Task.checkCancellation()
            if let capture, let (relative, before) = capture.files.first {
                // New paths must still be absent at the atomic rename. Rewrites
                // preserve permissions and skip touching identical bytes.
                if before.data != data {
                    try EditHistory.Snapshot(data: data, mode: before.mode ?? 0o666)
                        .restore(relative, in: workspaceURL, replacing: before, creating: before.data == nil)
                }
            } else {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            }
            var result = ToolResult.ok("Wrote \(data.count) bytes to \(url.path).", attachment: url.path)
            result.fileWriteCheckpoint = checkpoint
            let verified = try capture?.verifyWrite(in: workspaceURL, written: data)
            if context.trackFileWrites { result.editChanges = verified }
            return result
        } catch {
            return .fail(error.localizedDescription)
        }
    }

    private func createDocument(_ call: ToolCall) async -> ToolResult {
        guard context.enabledFileEdits, !context.readOnly else { return .fail("File editing is disabled in Settings.") }
        guard let path = call.string("path"), !path.isEmpty, let content = call.string("content") else {
            return .fail("create_document requires path and content.")
        }
        let format = call.string("format") ?? URL(fileURLWithPath: path).pathExtension
        let relative = ProjectFileTree.relativePath(of: resolve(path), in: workspaceURL)
        guard !relative.hasPrefix("/"), !relative.isEmpty, !path.hasSuffix("/") else {
            return .fail("New files must stay inside the project folder.")
        }
        let url = resolve(relative)
        do {
            try ensureWriteAllowed(url)
            let created = try DocumentWriter.create(
                name: relative,
                format: format.isEmpty ? "md" : format,
                content: content,
                in: workspaceURL
            )
            return .ok("Created \(created.path).", attachment: created.path)
        } catch {
            return .fail(error.localizedDescription)
        }
    }

    private static let ignoredDirectories = [".git", ".build", "node_modules", "DerivedData"]
    private static let gitOptions = ["-c", "core.fsmonitor=false", "-c", "core.quotePath=false"]

    private static func hasRepository(at directory: URL) -> Bool {
        var candidate = directory.resolvingSymlinksInPath()
        while candidate.path != "/" {
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent(".git").path) { return true }
            candidate.deleteLastPathComponent()
        }
        return false
    }

    private func searchFiles(_ call: ToolCall) async -> ToolResult {
        guard let query = call.string("query"), !query.isEmpty, !query.contains("\0"),
              call.string("glob")?.contains("\0") != true else {
            return .fail("search_files requires a query.")
        }
        let root = resolve(call.string("path") ?? ".")
        let limit = min(max(call.int("limit") ?? 100, 1), 500)
        if WorkspacePath.isAvailable(root), Self.hasRepository(at: root) {
            return await searchRepository(call, root: root, query: query, limit: limit)
        }
        // BSD grep's -p skips symlinks. Prune before capture so ignored
        // files cannot exhaust the output budget or hide actual matches.
        var arguments = ["-R", "-p", "-n", "-H", "--binary-files=without-match"]
        arguments += Self.ignoredDirectories.map { "--exclude-dir=\($0)" }
        if call.bool("literal") == true { arguments.append("-F") }
        if call.bool("ignore_case") == true { arguments.append("-i") }
        if let glob = call.string("glob"), !glob.isEmpty {
            arguments.append("--include=\(glob)")
        }
        arguments.append(contentsOf: ["--", query, root.path])
        let result = await runProcess(
            "/usr/bin/grep",
            arguments,
            directory: workspaceURL,
            timeout: 30
        )
        if result.code == 1 {
            return .ok("No matches for \(query).")
        }
        guard result.code == 0 else {
            return .fail(result.text.isEmpty ? "Search failed." : result.text)
        }
        let lines = result.text.split(separator: "\n")
        let notice = lines.count > limit ? "\n… more matches. Narrow the query or increase limit." : ""
        return .ok(lines.prefix(limit).joined(separator: "\n") + notice)
    }

    private func searchRepository(_ call: ToolCall, root: URL, query: String, limit: Int) async -> ToolResult {
        var scope = "."
        if let glob = call.string("glob"), !glob.isEmpty {
            guard !glob.hasPrefix("/"), !glob.split(separator: "/").contains("..") else {
                return .fail("Use a glob relative to the search path.")
            }
            scope = ":(glob)" + (glob.contains("/") ? glob : "**/" + glob)
        }
        let exclusions = Self.ignoredDirectories.map { ":(exclude,glob)**/\($0)/**" }
        var options = Self.gitOptions + ["-c", "grep.column=false", "-c", "grep.fullName=false",
            "grep", "-I", "-H", "-n", "--no-color", "--no-textconv", "--threads=2"]
        options.append(call.bool("literal") == true ? "-F" : "-G")
        if call.bool("ignore_case") == true { options.append("-i") }
        var seen = Set<Substring>()
        var lines = [String]()
        var remaining = context.maxOutputCharacters - 100
        // The --untracked mode alone omits tracked paths matching an ignore
        // rule. Prefer tracked code, then include newly created files.
        for extra in [[], ["--untracked", "--exclude-standard"]] {
            let arguments = options + extra + ["-e", query, "--", scope] + exclusions
            let result = await runProcess("/usr/bin/git", arguments, directory: root, timeout: 15)
            if result.code == 1 { continue }
            guard result.code == 0 else {
                return .fail(result.timedOut ? "Search timed out." : (result.text.isEmpty ? "Search failed." : result.text))
            }
            for line in result.text.split(separator: "\n") where seen.insert(line).inserted {
                let entry = "\(root.path)/\(line)"
                if lines.count >= limit || entry.utf8.count > remaining || line == "… output truncated …" {
                    if lines.isEmpty { lines.append(String(entry.prefix(remaining))) }
                    lines.append("… search truncated. Narrow the path or query, or increase limit.")
                    return .ok(lines.joined(separator: "\n"))
                }
                lines.append(entry)
                remaining -= entry.utf8.count + 1
            }
        }
        return .ok(lines.isEmpty ? "No matches for \(query)." : lines.joined(separator: "\n"))
    }

    private func readSkill(_ call: ToolCall) -> ToolResult {
        guard let name = call.string("name"), !name.isEmpty else {
            return .fail("read_skill requires a name.")
        }
        let skill: Skill
        do { skill = try Skill.resolve(name, in: context.skills) }
        catch { return .fail(error.localizedDescription) }
        guard let text = skill.read() else {
            return .fail("Could not read \(skill.path).")
        }
        return .ok(String(text.prefix(60_000)))
    }

    private func viewImage(_ call: ToolCall) -> ToolResult {
        guard let path = call.string("path"), !path.isEmpty else {
            return .fail("view_image requires a path.")
        }
        let url = resolve(path)
        guard let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return .fail("Could not open \(url.path) as a regular file.")
        }
        if PDFLoader.isPDF(path: url.path) {
            guard let size = values.fileSize, size <= 10_000_000 else { return .fail("Expected a PDF up to 10 MB.") }
            guard let document = CGPDFDocument(url as CFURL), document.isUnlocked, document.numberOfPages > 0 else {
                return .fail("Could not read the PDF.")
            }
        } else {
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true,
                  let size = values.fileSize, size <= 10_000_000,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  CGImageSourceGetCount(source) > 0,
                  CGImageSourceCopyPropertiesAtIndex(source, 0, nil) != nil else {
                return .fail("Expected a readable image up to 10 MB or a PDF. Use read_file for text.")
            }
        }
        return .ok("Attached \(url.lastPathComponent) for viewing.", attachment: url.path)
    }

    private func applyPatch(_ call: ToolCall) async -> ToolResult {
        guard context.enabledFileEdits, !context.readOnly else { return .fail("File editing is disabled in Settings.") }
        guard let patch = call.string("patch"), !patch.isEmpty else {
            return .fail("apply_patch requires a patch.")
        }
        let capture = context.trackFileWrites ? EditHistory.prepare(patch: patch, in: workspaceURL) : nil
        var result = await applyUnifiedPatch(patch, reverse: false)
        if context.trackFileWrites, result.status == .succeeded, patch.utf8.count <= 256 * 1024 {
            result.editChanges = capture?.finish(in: workspaceURL)
            result.patchCheckpoint = PatchCheckpoint(patch: patch, workspace: WorkspacePath.canonical(workspaceURL).path)
        }
        return result
    }

    func undoPatch(_ checkpoint: PatchCheckpoint) async -> ToolResult {
        guard context.enabledFileEdits, !context.readOnly, context.sandbox != .readOnly,
              checkpoint.workspace == WorkspacePath.canonical(workspaceURL).path else {
            return .fail("This patch can only be reversed in its original editable workspace.")
        }
        return await applyUnifiedPatch(checkpoint.patch, reverse: true)
    }

    private func applyUnifiedPatch(_ patch: String, reverse: Bool) async -> ToolResult {
        do {
            try ensureWriteAllowed(workspaceURL)
        } catch {
            return .fail(error.localizedDescription)
        }
        let patchURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("talos-\(UUID().uuidString).patch")
        do {
            // A tool response may omit the diff terminator. Git still
            // requires it even for hunks marked "No newline at end of file".
            let terminated = patch.utf8.last == 10 ? patch : patch + "\n"
            try terminated.write(to: patchURL, atomically: true, encoding: .utf8)
        } catch {
            return .fail("Could not stage the patch: \(error.localizedDescription)")
        }
        defer { try? FileManager.default.removeItem(at: patchURL) }

        var arguments = ["apply", "--whitespace=nowarn"]
        if reverse { arguments.append("--reverse") }
        arguments.append(patchURL.path)
        // Git can discover a parent repository and strip the workspace
        // prefix from diff paths. Apply and undo must address exactly the
        // files shown in the preview and captured by EditHistory.
        guard let physical = WorkspacePath.physicalPath(workspaceURL) else {
            return .fail("The patch workspace is no longer available.")
        }
        let parent = (physical as NSString).deletingLastPathComponent
        guard !parent.contains(":") else {
            return .fail("Git cannot isolate a patch inside a parent path containing a colon.")
        }
        let command = shellCommand("/usr/bin/git", arguments)
        let git = await Self.runProcessDirect(
            command.0, command.1, directory: workspaceURL, timeout: 30,
            environment: ["GIT_CEILING_DIRECTORIES": parent],
            removingEnvironment: ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE"]
        )
        if git.code == 0 {
            return .ok(git.text.isEmpty ? (reverse ? "Patch reversed." : "Patch applied.") : git.text)
        }
        // git apply rejects paths outside the working directory and edits
        // through symlinks. A second patch engine could bypass those checks or
        // apply only part of a failed patch.
        return .fail("Could not \(reverse ? "reverse" : "apply") the patch:\n\(git.text)")
    }

    @MainActor
    private func runSearchCodebase(_ call: ToolCall) async -> ToolResult {
        guard context.enabledSemanticIndex, context.enabledFileEdits else {
            return .fail("Semantic codebase search is disabled in Settings.")
        }
        let index = semanticIndex ?? .shared
        let action = (call.string("action") ?? "search").lowercased()
        switch action {
        case "related":
            guard let path = call.string("path"), !path.isEmpty else {
                return .fail("Related files require a workspace-relative path.")
            }
            do {
                return .ok(try await index.related(workspace: workspaceURL, path: path, limit: call.int("limit") ?? 12))
            } catch {
                return .fail(error.localizedDescription)
            }
        case "status", "rebuild":
            do {
                let status: SemanticIndexStatus
                if action == "rebuild" {
                    status = try await index.rebuild(workspace: workspaceURL)
                } else {
                    status = await index.status(workspace: workspaceURL)
                }
                var lines = [
                    "Workspace: \(status.workspace)",
                    "Embedding: \(status.embedding)",
                    "Files: \(status.files) · Chunks: \(status.chunks)",
                    "Cached vectors: \(status.cachedFiles) file\(status.cachedFiles == 1 ? "" : "s")",
                ]
                if let builtAt = status.builtAt {
                    lines.append("Built: \(builtAt.formatted(date: .abbreviated, time: .standard))")
                } else {
                    lines.append("Built: never (the first search builds the index)")
                }
                if status.isStale { lines.append("State: stale (next search will rebuild)") }
                return .ok(lines.joined(separator: "\n"))
            } catch {
                return .fail(error.localizedDescription)
            }
        default:
            guard let query = call.string("query") ?? call.string("text"), !query.isEmpty else {
                return .fail("search_codebase requires a query.")
            }
            let limit = min(max(call.int("limit") ?? 8, 1), 25)
            let prefix = call.string("path")
            do {
                let result = try await index.search(
                    query: query,
                    workspace: workspaceURL,
                    pathPrefix: prefix,
                    limit: limit
                )
                guard !result.hits.isEmpty else {
                    return .ok("No semantic matches for \(query).")
                }
                var blocks: [String] = [
                    "Semantic index: \(result.status.chunks) chunks from \(result.status.files) files (\(result.status.embedding)).",
                ]
                for (offset, hit) in result.hits.enumerated() {
                    let text = truncate(hit.text)
                    blocks.append(
                        "\(offset + 1). \(hit.path):\(hit.startLine)-\(hit.endLine) · score \(String(format: "%.2f", hit.score))\n\(text)"
                    )
                }
                return .ok(truncate(blocks.joined(separator: "\n\n")))
            } catch {
                return .fail(error.localizedDescription)
            }
        }
    }

    private func runTerminal(_ call: ToolCall) async -> ToolResult {
        guard context.enabledShell, !context.readOnly else {
            return .fail("Shell access is disabled in Settings.")
        }
        let action = (call.string("action") ?? "run").lowercased()
        do {
            try Task.checkCancellation()
            func session() async throws -> TerminalSession {
                try await TerminalManager.shared.session(for: context.workspace, profile: sandboxProfile())
            }
            switch action {
            case "run":
                guard let command = call.string("command"), !command.isEmpty else {
                    return .fail("terminal run requires a command.")
                }
                let timeout = min(max(call.int("timeout_seconds") ?? 30, 1), 120)
                let result = try await session().run(command, timeout: TimeInterval(timeout))
                let body = truncate(result.output)
                if result.timedOut {
                    return .fail(
                        "Command still running after \(timeout)s. Use action \"read\" for more output, \"send\" for input, or \"interrupt\" to stop it.\n\n\(body)"
                    )
                }
                let code = result.exitCode ?? -1
                return ToolResult(
                    status: code == 0 ? .succeeded : .failed,
                    output: "exit \(code)\n\n\(body)"
                )
            case "send":
                let text = call.string("text") ?? call.string("command") ?? ""
                guard !text.isEmpty else {
                    return .fail("terminal send requires text.")
                }
                try await session().send(text)
                return .ok("Sent \(text.count) characters to the terminal.")
            case "read":
                let text = try await session().read()
                return .ok(text.isEmpty ? "(no output)" : truncate(text))
            case "interrupt":
                try await session().interrupt()
                return .ok("Sent Ctrl-C to the terminal.")
            case "close":
                await TerminalManager.shared.close(for: context.workspace)
                return .ok("Terminal closed.")
            default:
                return .fail("Unknown terminal action '\(action)'. Use run, send, read, interrupt, or close.")
            }
        } catch {
            return .fail(error.localizedDescription)
        }
    }

    private func runLSP(_ call: ToolCall) async -> ToolResult {
        guard context.enabledLSP else {
            return .fail("Language-server tools are disabled in Settings.")
        }
        let action = (call.string("action") ?? "diagnostics").lowercased()
        let rawPath = call.string("path") ?? call.string("file") ?? "."
        let url = resolve(rawPath)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return .fail("No file or directory at \(url.path).")
        }
        switch action {
        case "diagnostics":
            let paths: [String]
            if isDirectory.boolValue {
                paths = await LSPManager.shared.candidateFiles(
                    in: url,
                    limit: min(max(call.int("limit") ?? 25, 1), 100)
                )
            } else {
                paths = [url.resolvingSymlinksInPath().path]
            }
            guard !paths.isEmpty else {
                return .ok("No source files with a configured language server under \(url.path).")
            }
            let result = await LSPManager.shared.diagnostics(
                paths: paths,
                timeout: Double(min(max(call.int("timeout_seconds") ?? 12, 3), 60)),
                limit: paths.count
            )
            guard !Task.isCancelled else { return .fail("Diagnostics cancelled.") }
            var lines: [String] = []
            let byFile = Dictionary(grouping: result.results, by: \.path)
            for path in paths {
                let rows = (byFile[path] ?? []).sorted { ($0.line, $0.column) < ($1.line, $1.column) }
                guard !rows.isEmpty else { continue }
                lines.append("\(path):")
                for row in rows {
                    let source = row.source.map { " [\($0)]" } ?? ""
                    let code = row.code.map { " (\($0))" } ?? ""
                    lines.append(
                        "  \(row.line):\(row.column) \(row.severityLabel): \(row.message)\(source)\(code)"
                    )
                }
            }
            let errors = result.results.filter { $0.severity == 1 }.count
            let warnings = result.results.filter { $0.severity == 2 }.count
            let checked = paths.count - result.failures.count
            var summary = "Checked \(checked) file\(checked == 1 ? "" : "s"): "
            summary += "\(errors) error\(errors == 1 ? "" : "s"), \(warnings) warning\(warnings == 1 ? "" : "s"), "
            summary += "\(result.results.count) diagnostic\(result.results.count == 1 ? "" : "s")."
            if !result.failures.isEmpty {
                summary += "\nCould not check:\n" + result.failures.joined(separator: "\n")
                return .fail(([summary] + lines).joined(separator: "\n"))
            }
            if lines.isEmpty {
                return .ok(summary + "\nNo diagnostics.")
            }
            return .ok(summary + "\n\n" + lines.joined(separator: "\n"))
        case "symbols":
            guard !isDirectory.boolValue else { return .fail("symbols requires a file path.") }
            do {
                let symbols = try await LSPManager.shared.symbols(path: url.path)
                guard !symbols.isEmpty else { return .ok("No symbols reported for \(url.path).") }
                let body = symbols.map { symbol in
                    let detail = symbol.detail.map { " — \($0)" } ?? ""
                    return "\(symbol.line):\(symbol.column) \(symbol.kind) \(symbol.name)\(detail)"
                }.joined(separator: "\n")
                return .ok("\(symbols.count) symbols in \(url.path)\n\(body)")
            } catch {
                return .fail(error.localizedDescription)
            }
        case "code_actions":
            guard !isDirectory.boolValue else { return .fail("code_actions requires a file path.") }
            let line = call.int("line") ?? 1
            let character = call.int("character") ?? 1
            do {
                let actions = try await LSPManager.shared.codeActions(
                    path: url.path,
                    line: line,
                    character: character
                )
                guard !actions.isEmpty else {
                    return .ok("No code actions at \(url.path):\(line):\(character).")
                }
                let body = actions.map { action in
                    let kind = action.kind.map { " [\($0)]" } ?? ""
                    let edit = action.hasEdit ? "" : " (no edit; editor command only)"
                    return "\(action.index + 1). \(action.title)\(kind)\(edit)"
                }.joined(separator: "\n")
                return .ok("\(actions.count) code actions at \(url.path):\(line):\(character)\n\(body)")
            } catch {
                return .fail(error.localizedDescription)
            }
        case "apply_code_action", "apply":
            guard context.enabledFileEdits, !context.readOnly else {
                return .fail("Applying code actions is disabled in Settings.")
            }
            guard !isDirectory.boolValue else { return .fail("apply_code_action requires a file path.") }
            guard let title = call.string("title"), !title.isEmpty else {
                return .fail("apply_code_action requires a title from code_actions.")
            }
            do {
                try ensureWriteAllowed(url)
                let target = try EditHistory.TextEdit(file: url, in: workspaceURL)
                let result = try await LSPManager.shared.applyCodeAction(
                    path: url.path,
                    target: target,
                    line: call.int("line") ?? 1,
                    character: call.int("character") ?? 1,
                    title: title
                )
                let files = result.changedFiles.isEmpty ? "no files" : result.changedFiles.joined(separator: "\n")
                var output = ToolResult.ok("Applied '\(result.title)': \(result.editCount) edit\(result.editCount == 1 ? "" : "s").\n\(files)")
                if context.trackFileWrites { output.editChanges = target.capture.finish(in: workspaceURL) }
                return output
            } catch {
                return .fail(error.localizedDescription)
            }
        case "format":
            guard context.enabledFileEdits, !context.readOnly else {
                return .fail("Formatting is disabled in Settings.")
            }
            guard !isDirectory.boolValue else { return .fail("format requires a file path.") }
            do {
                try ensureWriteAllowed(url)
                let target = try EditHistory.TextEdit(file: url, in: workspaceURL)
                let result = try await LSPManager.shared.format(path: url.path, target: target)
                if result.editCount == 0 {
                    return .ok("No formatting changes for \(url.path).")
                }
                var output = ToolResult.ok("Formatted \(url.path) with \(result.editCount) edit\(result.editCount == 1 ? "" : "s").")
                if context.trackFileWrites { output.editChanges = target.capture.finish(in: workspaceURL) }
                return output
            } catch {
                return .fail(error.localizedDescription)
            }
        default:
            return .fail("Unknown lsp action '\(action)'. Use diagnostics, symbols, code_actions, apply_code_action, or format.")
        }
    }

    @MainActor
    private func runComputer(_ call: ToolCall, approvalFocus: DesktopApprovalFocus? = nil) async -> ToolResult {
        guard context.enabledComputerUse else { return .fail("Computer use is disabled in Settings.") }
        guard let action = call.string("action"), !action.isEmpty else {
            return .fail("computer requires an action.")
        }

        guard !Task.isCancelled else { return .fail("Computer action cancelled.") }
        let mutatesDesktop = !["screenshot", "frontmost_app", "list_windows"].contains(action)
        let needsAccessibility = ["move", "click", "drag", "type", "key", "scroll"].contains(action)
        if call.requiresKeyboardTarget && call.string("expected_app") == nil {
            return .fail("Keyboard input requires expected_app.")
        }
        if let approvalFocus, ToolPermission.accessibility, call.requiresKeyboardTarget || action == "scroll" {
            do {
                guard try await approvalFocus.prepareForInput() else {
                    return .fail("The approved app changed focus or relaunched. Read the current desktop before sending input.")
                }
            } catch {
                return .fail("Computer action cancelled before input was sent.")
            }
        }
        guard !Task.isCancelled else { return .fail("Computer action cancelled.") }
        let foreground = NSWorkspace.shared.frontmostApplication
        if needsAccessibility, call.arguments["expected_app"] != nil,
           !DesktopApprovalFocus.matchesTarget(call, bundleID: foreground?.bundleIdentifier, name: foreground?.localizedName) {
            return .fail("The expected app is no longer frontmost. Read the current desktop before sending input.")
        }
        if let approvalFocus, foreground?.processIdentifier != approvalFocus.processID {
            return .fail("The approved app is no longer frontmost. Read the current desktop before sending input.")
        }
        let point = desktopPoint(call, xKey: "x", yKey: "y")
        let activity = mutatesDesktop && (!needsAccessibility || ToolPermission.accessibility)
            ? ComputerActivityController.shared.begin(action: action, point: point) : nil
        defer { if let activity { ComputerActivityController.shared.end(activity) } }
        switch action {
        case "screenshot":
            ComputerActivityController.shared.hide()
            guard ToolPermission.screenRecording else {
                return .fail("Screen Recording is not enabled for Talos. Enable it in System Settings, then try again.")
            }
            let request: ScreenshotRequest
            do {
                request = try ScreenshotRequest(call, displays: NSScreen.screens.map { ComputerActivityController.bounds(for: $0) })
            } catch {
                return .fail(error.localizedDescription)
            }
            let bounds = request.bounds
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("TalosScreenshots")
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let path = directory.appendingPathComponent("talos-\(UUID().uuidString).png")
            let result = await Self.runProcessDirect(
                "/usr/sbin/screencapture",
                ["-x", "-R\(Int(bounds.minX)),\(Int(bounds.minY)),\(Int(bounds.width)),\(Int(bounds.height))", path.path],
                directory: directory,
                timeout: 15
            )
            guard result.code == 0 else {
                return .fail("Screenshot failed: \(result.text)")
            }
            guard let source = CGImageSourceCreateWithURL(path as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
                  let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
                  width > 0, height > 0 else {
                return .fail("The screenshot file could not be read.")
            }
            let id = ComputerActivityController.shared.registerCapture(
                displayBounds: request.displayBounds, bounds: bounds, pixels: CGSize(width: width, height: height)
            )
            return .ok(
                "Screenshot \(id.uuidString), \(width)x\(height) pixels. Desktop bounds: x=\(Int(bounds.minX)), y=\(Int(bounds.minY)), width=\(Int(bounds.width)), height=\(Int(bounds.height)) points. For image pixels, pass capture_id=\(id.uuidString). Without capture_id, pass global desktop points.",
                attachment: path.path
            )

        case "frontmost_app":
            guard let app = NSWorkspace.shared.frontmostApplication else {
                return .fail("No frontmost application.")
            }
            return .ok("\(app.localizedName ?? "Unknown") — \(app.bundleIdentifier ?? "no bundle id") (pid \(app.processIdentifier))")

        case "list_windows":
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            guard let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
                return .fail("Could not list windows.")
            }
            let lines = raw.prefix(25).compactMap { window -> String? in
                guard let owner = window[kCGWindowOwnerName as String] as? String else { return nil }
                let name = window[kCGWindowName as String] as? String ?? ""
                let bounds = window[kCGWindowBounds as String] as? [String: Any] ?? [:]
                let x = bounds["X"] ?? ""
                let y = bounds["Y"] ?? ""
                let w = bounds["Width"] ?? ""
                let h = bounds["Height"] ?? ""
                return "\(owner) | \(name) | \(x),\(y) \(w)x\(h)"
            }
            return .ok(lines.joined(separator: "\n"))

        case "move", "click", "drag", "scroll":
            guard ToolPermission.accessibility else {
                return .fail("Accessibility is not enabled for Talos. Enable it in System Settings, then try again.")
            }
            let end = action == "drag" ? desktopPoint(call, xKey: "end_x", yKey: "end_y") : nil
            let pointer = DesktopPointer.system(target: action == "scroll" ? approvalFocus?.processID : nil)
            return await pointer.perform(action, at: point, end: end, call: call)

        case "type":
            guard ToolPermission.accessibility else {
                return .fail("Accessibility is not enabled for Talos. Enable it in System Settings, then try again.")
            }
            guard let text = call.string("text"), !text.isEmpty else {
                return .fail("computer type requires text.")
            }
            guard let focus = approvalFocus ?? DesktopApprovalFocus.capture(for: call) else {
                return .fail("The expected app is no longer frontmost. No text was sent.")
            }
            let pasteboard = inputPasteboardName.map { NSPasteboard(name: $0) } ?? .general
            return await DesktopPaste.send(text, on: pasteboard) {
                postKey(9, flags: .maskCommand, to: focus)
            }

        case "key":
            guard ToolPermission.accessibility else {
                return .fail("Accessibility is not enabled for Talos. Enable it in System Settings, then try again.")
            }
            guard let key = call.string("key"), !key.isEmpty else {
                return .fail("computer key requires a key combination.")
            }
            guard let parsed = Self.parseKey(key) else {
                return .fail("Unknown key combination '\(key)'.")
            }
            guard let focus = approvalFocus ?? DesktopApprovalFocus.capture(for: call),
                  postKey(parsed.code, flags: parsed.flags, to: focus) else {
                return .fail("Could not confirm the approved app or send the shortcut.")
            }
            return .ok("Pressed \(key).")

        case "activate_app":
            guard let name = call.string("app"), !name.isEmpty else {
                return .fail("computer activate_app requires app.")
            }
            guard let app = NSWorkspace.shared.runningApplications.first(where: {
                $0.localizedName == name || $0.bundleIdentifier == name
            }) else {
                return .fail("No running app matches '\(name)'.")
            }
            do {
                if try await app.activateAndConfirmForeground(reopenIfNeeded: true) {
                    return .ok("Activated \(app.localizedName ?? name).")
                }
            } catch {
                return .fail("Activation cancelled. Check which app has focus.")
            }
            return .fail("\(app.localizedName ?? name) did not become frontmost.")

        case "open_url":
            return Self.openDesktopURL(call.string("url")) { NSWorkspace.shared.open($0) }

        default:
            return .fail("Unknown computer action '\(action)'.")
        }
    }

    @MainActor
    private func desktopPoint(_ call: ToolCall, xKey: String, yKey: String) -> CGPoint? {
        guard let x = call.desktopInteger(xKey), let y = call.desktopInteger(yKey) else { return nil }
        let point = CGPoint(x: x, y: y)
        if call.arguments["capture_id"] != nil {
            guard let text = call.string("capture_id"), let id = UUID(uuidString: text) else { return nil }
            return ComputerActivityController.shared.desktopPoint(for: point, captureID: id)
        }
        return NSScreen.screens.contains { ComputerActivityController.bounds(for: $0)?.contains(point) == true } ? point : nil
    }

    static func openDesktopURL(_ raw: String?, using open: (URL) -> Bool) -> ToolResult {
        guard let raw, let url = URL(string: raw), let scheme = url.scheme,
              !["http", "https"].contains(scheme.lowercased()) || url.host?.isEmpty == false else {
            return .fail("computer open_url requires an absolute URL.")
        }
        guard open(url) else { return .fail("The system could not open \(raw).") }
        return .ok("Opened \(raw).")
    }

    @MainActor
    private func runBrowserCDP(_ call: ToolCall) async -> ToolResult {
        guard context.enabledBrowser else {
            return .fail("Browser control is disabled in Settings.")
        }
        let action = call.string("action") ?? "read"
        do {
            let result = try await CDPController.shared.perform(
                action: action,
                endpoint: context.cdpEndpoint,
                expectedURL: call.string("expected_url"),
                url: call.string("url"),
                expression: call.string("expression"),
                selector: call.string("selector"),
                text: call.string("text")
            )
            return .ok(result.output, attachment: result.attachment)
        } catch {
            return .fail(error.localizedDescription)
        }
    }

    @MainActor
    private func runBrowser(_ call: ToolCall, approvalFocus: DesktopApprovalFocus?) async -> ToolResult {
        guard context.enabledBrowser else { return .fail("Browser control is disabled in Settings.") }
        guard let action = call.string("action"), !action.isEmpty else {
            return .fail("browser requires an action.")
        }
        let controller = browserController ?? .shared
        switch action {
        case "read":
            return controller.read(
                query: call.string("query"),
                offset: call.int("offset") ?? 0,
                expectedURL: call.string("expected_url")
            )
        case "click":
            guard let index = call.int("index") else {
                return .fail("browser click requires index. Run browser read first.")
            }
            return controller.click(index: index, snapshot: call.string("snapshot_id"))
        case "type":
            guard let index = call.int("index"), let text = call.string("text") else {
                return .fail("browser type requires index and text.")
            }
            return await controller.type(index: index, text: text, snapshot: call.string("snapshot_id"))
        case "navigate":
            guard let raw = call.string("url"), let url = URL(string: raw) else {
                return .fail("browser navigate requires a URL.")
            }
            return await controller.navigate(to: url)
        case "screenshot":
            ComputerActivityController.shared.hide()
            return await controller.screenshot { bounds, path in
                let rectangle = "\(Int(bounds.minX)),\(Int(bounds.minY)),\(Int(bounds.width)),\(Int(bounds.height))"
                let result = await Self.runProcessDirect(
                    "/usr/sbin/screencapture", ["-x", "-R" + rectangle, path.path],
                    directory: path.deletingLastPathComponent(), timeout: 15
                )
                return result.code == 0 ? nil : .fail("Browser screenshot failed: \(result.text)")
            }
        case "key", "back", "forward", "reload":
            let shortcuts = ["back": "cmd+[", "forward": "cmd+]", "reload": "cmd+r"]
            guard let key = shortcuts[action] ?? call.string("key"), !key.isEmpty else {
                return .fail("browser key requires key.")
            }
            guard let focus = approvalFocus ?? DesktopApprovalFocus.capture(for: call),
                  let browser = NSRunningApplication(processIdentifier: focus.processID),
                  let bundleID = browser.bundleIdentifier,
                  DesktopApprovalFocus.matchesTarget(call, bundleID: bundleID, name: browser.localizedName) else {
                return .fail("Activate the intended Safari or Chrome window before sending a browser shortcut.")
            }
            return await runComputer(ToolCall(name: "computer", arguments: [
                "action": .string("key"),
                "key": .string(key),
                "expected_app": .string(bundleID)
            ]), approvalFocus: focus)
        case "scroll":
            guard context.enabledComputerUse else { return .fail("Computer use is disabled in Settings.") }
            // Global wheel events may land in a different application under
            // the pointer. Require the browser captured before approval.
            guard let focus = approvalFocus,
                  let browser = NSRunningApplication(processIdentifier: focus.processID),
                  let bundleID = browser.bundleIdentifier,
                  DesktopApprovalFocus.matchesTarget(call, bundleID: bundleID, name: browser.localizedName) else {
                return .fail("Activate the intended Safari or Chrome window before scrolling.")
            }
            var arguments = call.arguments.filter { ["dx", "dy"].contains($0.key) }
            arguments["action"] = .string("scroll")
            arguments["expected_app"] = .string(bundleID)
            return await runComputer(ToolCall(name: "computer", arguments: arguments), approvalFocus: focus)
        default:
            return .fail("Unknown browser action '\(action)'.")
        }
    }

    private func webFetch(_ call: ToolCall) async -> ToolResult {
        guard context.enabledWeb else { return .fail("Web tools are disabled in Settings.") }
        guard context.network else {
            return .fail("Network access is disabled in Settings.")
        }
        guard let raw = call.string("url"), let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty else {
            return .fail("web_fetch requires an HTTP or HTTPS URL.")
        }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            request.setValue("Talos/0.2", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await (webSession ?? .shared).data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return .fail("The page returned an error.")
            }
            let html = String(decoding: data, as: UTF8.self)
            return .ok(truncate(stripHTML(html)))
        } catch {
            return .fail(error.localizedDescription)
        }
    }

    private func webSearch(_ call: ToolCall) async -> ToolResult {
        guard context.enabledWeb else { return .fail("Web tools are disabled in Settings.") }
        guard context.network else {
            return .fail("Network access is disabled in Settings.")
        }
        guard let query = call.string("query"), !query.isEmpty else {
            return .fail("web_search requires a query.")
        }
        var components = URLComponents(string: "https://html.duckduckgo.com/html/")
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        // Search providers decode a literal '+' as a space (for example C++).
        let encodedQuery = components?.percentEncodedQuery
        components?.percentEncodedQuery = encodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components?.url else { return .fail("Could not build the search URL.") }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 30
            request.setValue("Talos/0.2", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await (webSession ?? .shared).data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return .fail("The search provider returned an error.")
            }
            let html = String(decoding: data, as: UTF8.self)
            let pattern = #"<a\b(?=[^>]*\bclass=["']result__a["'])[^>]*\bhref=["']([^"']+)["'][^>]*>(.*?)</a>"#
            let regex = try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive])
            let range = NSRange(html.startIndex..<html.endIndex, in: html)
            let matches = regex.matches(in: html, range: range).prefix(8)
            guard !matches.isEmpty else {
                return .fail("No results were returned. DuckDuckGo may be rate-limiting this machine.")
            }
            let lines = matches.compactMap { match -> String? in
                guard let linkRange = Range(match.range(at: 1), in: html),
                      let titleRange = Range(match.range(at: 2), in: html) else { return nil }
                let raw = decodeEntities(String(html[linkRange]))
                guard let link = URL(string: raw, relativeTo: url)?.absoluteURL,
                      ["http", "https"].contains(link.scheme?.lowercased()) else { return nil }
                let title = stripHTML(String(html[titleRange]))
                return "- \(title)\n  \(link.absoluteString)"
            }
            guard !lines.isEmpty else { return .fail("No usable search results were returned.") }
            return .ok(truncate(lines.joined(separator: "\n")))
        } catch {
            return .fail(error.localizedDescription)
        }
    }

    private func resolve(_ path: String) -> URL {
        Self.resolve(path, in: workspaceURL)
    }

    static func resolve(_ path: String, in workspaceURL: URL) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        return workspaceURL.appendingPathComponent(expanded).standardizedFileURL
    }

    private func ensureWriteAllowed(_ url: URL) throws {
        if context.workspaceOnly, !WorkspacePath.contains(url, in: workspaceURL) {
            throw ToolError.message("This task can only edit its own worktree.")
        }
        switch context.sandbox {
        case .fullAccess:
            return
        case .readOnly:
            throw ToolError.message("The sandbox is read-only. Change the sandbox mode in Settings to edit files.")
        case .workspaceWrite:
            let roots = [
                workspaceURL,
                FileManager.default.temporaryDirectory.standardizedFileURL,
                URL(fileURLWithPath: "/tmp", isDirectory: true),
                URL(fileURLWithPath: "/private/tmp", isDirectory: true),
            ]
            guard roots.contains(where: { isWithin(url, $0) }) else {
                throw ToolError.message("The sandbox only permits writes inside \(workspaceURL.path) and temporary folders.")
            }
        }
    }

    private func isWithin(_ url: URL, _ root: URL) -> Bool {
        WorkspacePath.contains(url, in: root)
    }

    struct ProcessOutput: Sendable {
        let code: Int32
        let text: String
        let timedOut: Bool
    }

    private func runProcess(
        _ executable: String,
        _ arguments: [String],
        directory: URL,
        timeout: TimeInterval
    ) async -> ProcessOutput {
        let command = shellCommand(executable, arguments)
        return await Self.runProcessDirect(command.0, command.1, directory: directory, timeout: timeout)
    }

    private func shellCommand(_ executable: String, _ arguments: [String]) -> (String, [String]) {
        guard let profile = sandboxProfile() else { return (executable, arguments) }
        return ("/usr/bin/sandbox-exec", ["-p", profile, executable] + arguments)
    }

    static func runProcessDirect(
        _ executable: String,
        _ arguments: [String],
        directory: URL,
        timeout: TimeInterval,
        environment: [String: String] = [:],
        removingEnvironment: [String] = []
    ) async -> ProcessOutput {
        let cancelled = TimeoutFlag()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.currentDirectoryURL = directory
                var executionEnvironment = ProcessInfo.processInfo.environment
                for key in removingEnvironment { executionEnvironment.removeValue(forKey: key) }
                executionEnvironment.merge(environment) { _, new in new }
                executionEnvironment["PWD"] = directory.path
                process.environment = executionEnvironment
                let pipe = Pipe()
                let captured = ProcessCapture()
                let fd = pipe.fileHandleForReading.fileDescriptor
                var buffer = [UInt8](repeating: 0, count: 8192)
                func drain() {
                    for _ in 0..<32 {
                        let count = Darwin.read(fd, &buffer, buffer.count)
                        guard count > 0 else { return }
                        captured.append(Data(buffer.prefix(count)))
                    }
                }
                guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
                    return ProcessOutput(code: -1, text: "Could not configure command output.", timedOut: false)
                }
                process.standardOutput = pipe
                process.standardError = pipe
                process.standardInput = FileHandle.nullDevice
                guard !cancelled.isSet else {
                    return ProcessOutput(code: -1, text: "Cancelled.", timedOut: false)
                }
                do { try process.run() }
                catch { return ProcessOutput(code: -1, text: error.localizedDescription, timedOut: false) }
                try? pipe.fileHandleForWriting.close()
                let ownsGroup = getpgid(process.processIdentifier) == process.processIdentifier
                let deadline = Date().addingTimeInterval(timeout)
                var timedOut = false
                while process.isRunning {
                    drain()
                    if cancelled.isSet || Date() >= deadline {
                        timedOut = !cancelled.isSet
                        if ownsGroup { kill(-process.processIdentifier, SIGTERM) }
                        else { process.terminate() }
                        let stopDeadline = Date().addingTimeInterval(1)
                        while process.isRunning && Date() < stopDeadline { try? await Task.sleep(nanoseconds: 20_000_000) }
                        if process.isRunning {
                            kill(ownsGroup ? -process.processIdentifier : process.processIdentifier, SIGKILL)
                        }
                        break
                    }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                // After cancellation, never wait indefinitely for Foundation’s
                // termination notification.
                let exitCode: Int32 = process.isRunning || cancelled.isSet || timedOut ? -1 : process.terminationStatus
                // Drain bytes already delivered without waiting for descendants
                // that might keep inherited output descriptors open.
                drain()
                return ProcessOutput(code: exitCode,
                                     text: cancelled.isSet ? "Cancelled.\n" + captured.text : captured.text,
                                     timedOut: timedOut)
            }.value
        } onCancel: {
            cancelled.set()
        }
    }

    func sandboxProfile() -> String? {
        if context.sandbox == .fullAccess && context.network { return nil }
        var rules = ["(version 1)", "(allow default)"]
        if context.sandbox != .fullAccess {
            rules.append("(deny file-write*)")
            if context.sandbox == .workspaceWrite {
                // Seatbelt matches physical paths, including /private/var.
                let writable = [FileManager.default.temporaryDirectory, URL(fileURLWithPath: "/tmp"), workspaceURL]
                    .compactMap(WorkspacePath.physicalPath)
                let subpaths = writable.map { "    (subpath \(schemeString($0)))" }.joined(separator: "\n")
                rules.append("(allow file-write*\n\(subpaths)\n)")
            }
            rules.append(#"(allow file-write* (literal "/dev/null") (literal "/dev/stdout") (literal "/dev/stderr"))"#)
        }
        if !context.network {
            rules.append("(deny network*)")
        }
        return rules.joined(separator: "\n")
    }

    private func schemeString(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\""
    }

    private func stripHTML(_ html: String) -> String {
        var text = html
        text = text.replacingOccurrences(of: #"(?i)<(script|style)\b[\s\S]*?</\1\s*>"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)<br\s*/?>|</p>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        text = decodeEntities(text)
        text = text.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func decodeEntities(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private func truncate(_ text: String) -> String {
        text.count > context.maxOutputCharacters
            ? String(text.prefix(context.maxOutputCharacters)) + "\n… truncated …"
            : text
    }

    @MainActor
    private func postKey(_ code: CGKeyCode, flags: CGEventFlags, to focus: DesktopApprovalFocus) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false),
              !Task.isCancelled, let front = NSWorkspace.shared.frontmostApplication,
              focus.decision(foreground: front.processIdentifier, talos: ProcessInfo.processInfo.processIdentifier,
                             targetLaunchDate: front.launchDate) == .proceed else { return false }
        down.flags = flags
        up.flags = flags
        down.postToPid(focus.processID)
        up.postToPid(focus.processID)
        return true
    }

    static func parseKey(_ raw: String) -> (code: CGKeyCode, flags: CGEventFlags)? {
        let parts = raw.lowercased()
            .replacingOccurrences(of: " ", with: "")
            .split(separator: "+", omittingEmptySubsequences: false)
            .map(String.init)
        guard let key = parts.last, let code = keyCodes[key],
              let flags = modifierFlags(parts.dropLast()) else { return nil }
        return (code, flags)
    }

    private static let keyCodes: [String: CGKeyCode] = [
        "return": 36, "enter": 36, "tab": 48, "space": 49, "escape": 53, "esc": 53,
        "delete": 51, "backspace": 51, "left": 123, "right": 124, "down": 125, "up": 126,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "numpad0": 82, "numpad1": 83, "numpad2": 84, "numpad3": 85, "numpad4": 86,
        "numpad5": 87, "numpad6": 88, "numpad7": 89, "numpad8": 91, "numpad9": 92,
        "numpaddecimal": 65, "numpadenter": 76, "numpadplus": 69, "numpadminus": 78,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98,
        "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33,
        "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
        ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]

    fileprivate static func modifierFlags(_ modifiers: some Sequence<String>) -> CGEventFlags? {
        var flags: CGEventFlags = []
        for modifier in modifiers {
            switch modifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "option", "alt": flags.insert(.maskAlternate)
            case "control", "ctrl": flags.insert(.maskControl)
            default: return nil
            }
        }
        return flags
    }
}

private extension ToolCall {
    // Rounding a coordinate can move a click or crop onto a different target.
    func desktopInteger(_ key: String) -> Int? {
        if case .number(let value) = arguments[key] { return Int(exactly: value) }
        return int(key)
    }
}

struct ScreenshotRequest {
    let displayBounds: CGRect
    let bounds: CGRect

    init(_ call: ToolCall, displays: [CGRect?]) throws {
        let index = call.arguments["display"] == nil ? 1 : call.desktopInteger("display")
        guard let index, index > 0, index <= displays.count, let display = displays[index - 1] else {
            throw ToolError.message("Choose a connected display number from 1 to \(displays.count).")
        }
        let keys = ["region_x", "region_y", "region_width", "region_height"]
        var region: CGRect?
        if keys.contains(where: { call.arguments[$0] != nil }) {
            let values = keys.compactMap(call.desktopInteger)
            guard values.count == keys.count, values[2] > 0, values[3] > 0 else {
                throw ToolError.message("A capture region requires integer x, y, width and height, with positive dimensions.")
            }
            region = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        guard let capture = ComputerGeometry.captureBounds(region: region, display: display) else {
            throw ToolError.message("The capture region must lie wholly inside the selected display.")
        }
        displayBounds = display
        bounds = capture
    }
}

/// Keep event creation separate from global dispatch. An isolated runner can
/// observe the sequence, including the button release after an interrupted drag.
@MainActor
struct DesktopPointer {
    let post: (CGEvent) -> Void
    let matchesApp: (String) -> Bool
    let moveIndicator: (CGPoint) -> Void

    static func system(target: pid_t?) -> Self {
        Self(
            post: { event in
                if let target { event.postToPid(target) }
                else { event.post(tap: .cghidEventTap) }
            },
            matchesApp: { target in
                guard let app = NSWorkspace.shared.frontmostApplication else { return false }
                return app.bundleIdentifier == target || app.localizedName == target
            },
            moveIndicator: { ComputerActivityController.shared.moveIndicator(to: $0) }
        )
    }

    func perform(_ action: String, at point: CGPoint?, end: CGPoint?, call: ToolCall) async -> ToolResult {
        guard !Task.isCancelled else { return .fail("Pointer action cancelled.") }
        if action == "scroll" {
            let dx = call.desktopInteger("dx")
            let dy = call.desktopInteger("dy")
            guard call.arguments["dx"] == nil || dx != nil, call.arguments["dy"] == nil || dy != nil,
                  (dx ?? 0) != 0 || (dy ?? 0) != 0 else {
                return .fail("Scroll requires a nonzero integer dx or dy.")
            }
            if point == nil, ["x", "y", "capture_id"].contains(where: { call.arguments[$0] != nil }) {
                return .fail("Provide a valid scroll position.")
            }
            let horizontal = Int32(clamping: dx ?? 0)
            let vertical = Int32(clamping: dy ?? 0)
            guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                      wheel1: vertical, wheel2: horizontal, wheel3: 0) else {
                return .fail("Could not create the scroll event.")
            }
            if let point {
                guard postMouse(.mouseMoved, at: point) else { return .fail("Could not create the pointer event.") }
                event.location = point
            }
            post(event)
            return .ok("Scrolled by \(horizontal),\(vertical).")
        }
        guard let point else {
            return .fail("Provide valid x and y desktop points, or pixels from a fresh screenshot with capture_id.")
        }
        if action == "move" {
            return postMouse(.mouseMoved, at: point) ? .ok("Moved the pointer.") : .fail("Could not move the pointer.")
        }
        let buttons: [String: (CGMouseButton, CGEventType, CGEventType, CGEventType)] = [
            "left": (.left, .leftMouseDown, .leftMouseUp, .leftMouseDragged),
            "middle": (.center, .otherMouseDown, .otherMouseUp, .otherMouseDragged),
            "right": (.right, .rightMouseDown, .rightMouseUp, .rightMouseDragged)
        ]
        let buttonName = call.string("button")?.lowercased() ?? "left"
        let modifiers = call.string("modifiers")?.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let (button, down, up, dragged) = buttons[buttonName],
              call.arguments["button"] == nil || call.string("button") != nil,
              call.arguments["modifiers"] == nil || call.string("modifiers") != nil,
              let flags = ToolRunner.modifierFlags(modifiers ?? []) else {
            return .fail("Use left, right or middle with valid modifier keys.")
        }
        guard action == "click" || action == "drag" else { return .fail("Unknown pointer action.") }
        let count = call.arguments["click_count"] == nil ? 1 : call.desktopInteger("click_count")
        guard let count, (1...3).contains(count) else { return .fail("Click count must be an integer from 1 to 3.") }
        guard action != "drag" || end != nil else { return .fail("Drag requires valid end_x and end_y.") }
        guard postMouse(.mouseMoved, at: point) else { return .fail("Could not position the pointer.") }
        if action == "drag", let end {
            let duration = min(2_000, max(100, call.int("duration_ms") ?? 400))
            let points = ComputerGeometry.dragPoints(from: point, to: end, steps: duration / 16)
            // Reserve the release before sending a button-down event, even
            // if event creation or the next suspension fails mid-gesture.
            guard let release = mouseEvent(up, at: point, button: button, flags: flags),
                  postMouse(down, at: point, button: button, flags: flags) else {
                return .fail("Could not start the drag.")
            }
            defer { post(release) }
            for next in points {
                do { try await Task.sleep(for: .milliseconds(duration / points.count)) }
                catch { return .fail("Drag cancelled after dispatch. Check the application state.") }
                if let expected = call.string("expected_app"), !matchesApp(expected) {
                    return .fail("The app changed during the drag. Check the application state.")
                }
                guard postMouse(dragged, at: next, button: button, flags: flags) else { return .fail("Could not continue the drag.") }
                release.location = next
                moveIndicator(next)
            }
            return .ok("Dragged with the \(buttonName) button.")
        }
        for click in 1...count {
            guard !Task.isCancelled else { return .fail("Click cancelled. Check the application state.") }
            if let expected = call.string("expected_app"), !matchesApp(expected) {
                return .fail("The app changed before the click.")
            }
            guard let press = mouseEvent(down, at: point, button: button, flags: flags, click: click),
                  let release = mouseEvent(up, at: point, button: button, flags: flags, click: click) else {
                return .fail("Could not dispatch the click.")
            }
            post(press)
            post(release)
            if click < count {
                do { try await Task.sleep(for: .milliseconds(80)) }
                catch { return .fail("Click cancelled. Check the application state.") }
            }
        }
        return .ok("Clicked \(buttonName) at \(point.x),\(point.y).")
    }

    private func postMouse(_ type: CGEventType, at point: CGPoint, button: CGMouseButton = .left,
                           flags: CGEventFlags = []) -> Bool {
        guard let event = mouseEvent(type, at: point, button: button, flags: flags) else { return false }
        post(event)
        return true
    }

    private func mouseEvent(_ type: CGEventType, at point: CGPoint, button: CGMouseButton,
                            flags: CGEventFlags, click: Int = 1) -> CGEvent? {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.flags = flags
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(click))
        return event
    }
}

extension NSRunningApplication {
    @MainActor
    func activateAndConfirmForeground(
        reopenIfNeeded: Bool = false, onlyFrom sourceProcessID: pid_t? = nil
    ) async throws -> Bool {
        try Task.checkCancellation()
        let workspace = NSWorkspace.shared
        let foreground = workspace.frontmostApplication?.processIdentifier
        if foreground == processIdentifier { return true }
        if let sourceProcessID, foreground != sourceProcessID { return false }

        NSApp?.yieldActivation(to: self)
        _ = activate()
        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(50))
            let current = workspace.frontmostApplication?.processIdentifier
            if current == processIdentifier { return true }
            if let sourceProcessID, let current, current != sourceProcessID { return false }
        }
        guard reopenIfNeeded, !isTerminated, let bundleURL else { return false }
        if let sourceProcessID, workspace.frontmostApplication?.processIdentifier != sourceProcessID { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        guard let reopened = try? await workspace.openApplication(at: bundleURL, configuration: configuration),
              reopened.processIdentifier == processIdentifier else { return false }
        for _ in 0..<10 {
            try Task.checkCancellation()
            let current = workspace.frontmostApplication?.processIdentifier
            if current == processIdentifier { return true }
            if let sourceProcessID, let current, current != sourceProcessID { return false }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// The pipe callback and process worker share only this bounded buffer.
private final class ProcessCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var truncated = false
    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        let remaining = max(0, 120_000 - data.count)
        data.append(chunk.prefix(remaining))
        truncated = truncated || chunk.count > remaining
    }
    var text: String {
        lock.lock(); defer { lock.unlock() }
        let value = String(decoding: data, as: UTF8.self)
        return String(value.prefix(30_000)) + (truncated || value.count > 30_000 ? "\n… output truncated …" : "")
    }
}
