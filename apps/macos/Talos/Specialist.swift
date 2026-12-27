import Darwin
import Foundation
import TalosToolParser

struct Specialist: Decodable, Sendable {
    enum Tool: String, Decodable, Sendable {
        case readFile = "read_file", listFiles = "list_files", searchFiles = "search_files"
        case fetch = "web_fetch", search = "web_search"

        var web: Bool { self == .fetch || self == .search }
    }

    let name: String
    let description: String
    let instructions: String
    let tools: Set<Tool>
    let provider: Provider?
    let model: String?

    func choice(parent: ModelChoice, available: [ModelChoice]) throws -> ModelChoice {
        guard let provider, let model else { return parent }
        let requested = ModelChoice(provider: provider, id: model)
        guard available.contains(requested) else {
            throw ToolError.message("Agent \(name) requires unavailable model \(requested.display).")
        }
        return requested
    }

    func scoped(to parent: ToolContext) -> ToolContext {
        let web = parent.network && parent.enabledWeb && tools.contains(where: \.web)
        return ToolContext(workspace: parent.workspace, sandbox: .readOnly, network: web,
                           enabledShell: false, enabledFileEdits: parent.enabledFileEdits && tools.contains { !$0.web },
                           enabledComputerUse: false, enabledWeb: web, enabledBrowser: false,
                           enabledPlan: false, skills: [], mcpTools: [], readOnly: true,
                           workspaceOnly: true, enabledLSP: false, enabledSemanticIndex: false)
    }

    func permits(_ call: ToolCall, in context: ToolContext) -> Bool {
        guard let tool = Tool(rawValue: call.name), tools.contains(tool) else { return false }
        if tool.web { return context.network && context.enabledWeb }
        return context.enabledFileEdits
    }

    func prompt(in context: ToolContext) -> String {
        let allowed = tools.filter { $0.web ? context.enabledWeb : context.enabledFileEdits }
        let base = ToolPrompt.system(context: context).components(separatedBy: "\n").filter { line in
            !line.hasPrefix("- ") || allowed.contains { line.hasPrefix("- " + $0.rawValue + ":") }
        }.joined(separator: "\n")
        return base + "\nYou are a read-only specialist (\(name)). File access is limited to the workspace. "
            + "Only listed tools are available. Return findings to the parent.\n\n" + instructions
    }
}

struct SpecialistCatalog {
    private var entries: [String: Specialist] = [:]
    private var issues: [String] = []

    static func load(in workspace: URL) -> Self {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        return load(in: workspace, userDirectory: support?.appendingPathComponent("Talos"))
    }

    static func load(in workspace: URL, userDirectory: URL?) -> Self {
        var catalog = Self()
        if let userDirectory {
            catalog.read("agents.json", in: userDirectory, personal: true)
        }
        catalog.read(".talos/agents.json", in: workspace, personal: false)
        return catalog
    }

    var prompt: String {
        guard !entries.isEmpty || !issues.isEmpty else { return "" }
        var lines = ["Specialists for subagent or individual fanout tasks. Set the optional \"agent\" field to an exact name."]
        for key in entries.keys.sorted() {
            guard let entry = entries[key] else { continue }
            let route = entry.model.map { " (\(entry.provider?.title ?? "") · \($0))" } ?? ""
            lines.append("\(key)\(route): \(entry.description)")
        }
        return (lines + issues).joined(separator: "\n")
    }

    func resolve(_ name: String?) throws -> Specialist? {
        guard let name else { return nil }
        guard let specialist = entries[name] else {
            throw ToolError.message("Unknown specialist '\(name)'. " + (prompt.isEmpty ? "No agents configured." : prompt))
        }
        return specialist
    }

    private mutating func read(_ path: String, in root: URL, personal: Bool) {
        let base = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard base >= 0 else { return }
        defer { close(base) }
        let fd = openat(base, path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else {
            if errno != ENOENT { issues.append("Cannot open \(path). Check permissions and symlinks.") }
            return
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              !personal || (info.st_uid == geteuid() && info.st_mode & 0o022 == 0),
              let data = try? handle.read(upToCount: 65_537), data.count <= 65_536,
              let profiles = try? JSONDecoder().decode([Specialist].self, from: data),
              profiles.count <= 16 else {
            issues.append("Cannot load \(path). Check ownership, size, JSON and tool names.")
            return
        }
        for profile in profiles {
            let id = profile.name
            guard id.wholeMatch(of: #/[a-z0-9][a-z0-9_-]{0,39}/#) != nil,
                  (1...160).contains(profile.description.count), !profile.description.contains(where: \.isNewline),
                  (1...8_000).contains(profile.instructions.count), entries[id] == nil else {
                issues.append("Invalid or duplicate specialist in \(path).")
                continue
            }
            if profile.provider != nil || profile.model != nil {
                guard personal, profile.provider != nil, let model = profile.model,
                      (1...128).contains(model.count), !model.contains(where: \.isWhitespace) else {
                    issues.append("Agent \(id) ignored. Only personal agents can specify provider and model together.")
                    continue
                }
            }
            entries[id] = profile
        }
    }
}
