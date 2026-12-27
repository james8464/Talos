import Darwin
import Foundation
import AppKit

/// Bounded, plain-text frontmatter shared by skills and read-only specialists.
/// Only top-level scalar fields and indented description blocks are interpreted.
/// No YAML objects, shell expressions or linked resources are evaluated.
struct InstructionDocument {
    var fields = [String: String]()
    let body: String

    init?(_ source: String) {
        let text = source.drop(while: { $0 == "\u{FEFF}" })
        guard text.prefix(while: { !$0.isNewline }).trimmingCharacters(in: .whitespaces) == "---" else {
            body = String(text)
            return
        }
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).dropFirst()
        var block: String?
        while let raw = lines.popFirst() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if raw.first?.isWhitespace == true {
                if let block {
                    let separator = fields[block]?.isEmpty == false ? " " : ""
                    fields[block, default: ""] += separator + line
                }
                continue
            }
            block = nil
            if line == "---" || line == "..." {
                body = lines.first.map { String(text[$0.startIndex...]) } ?? ""
                return
            }
            guard let split = line.firstIndex(of: ":") else { return nil }
            let key = Self.scalar(line[..<split])
            guard !key.isEmpty, fields[key] == nil else { return nil }
            let value = Self.scalar(line[line.index(after: split)...])
            if key == "description", [">", "|", ">-", "|-", ">+", "|+"].contains(value) {
                block = key
                fields[key] = ""
            } else {
                fields[key] = value
            }
        }
        // Incomplete metadata may conceal invocation restrictions.
        return nil
    }

    private static func scalar(_ string: Substring) -> String {
        let value = string.trimmingCharacters(in: .whitespaces)
        if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
            return String(value.dropFirst().dropLast())
        }
        return value
    }

    /// Open below a previously established physical root. Reject symbolic
    /// links in any component and special files (including blocking FIFOs).
    static func read(_ source: String, metadataOnly: Bool = false) -> String? {
        let fd = open(source, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        let limit = 256 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
              let data = try? handle.read(upToCount: metadataOnly ? 16_384 : limit + 1),
              data.count <= limit else { return nil }
        if metadataOnly { return String(decoding: data, as: UTF8.self) }
        return String(data: data, encoding: .utf8)
    }

    static func entries(in root: String) -> [String] {
        let fd = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return [] }
        guard let directory = fdopendir(fd) else { close(fd); return [] }
        defer { closedir(directory) }
        var output = [String]()
        for _ in 0..<512 {
            guard let item = readdir(directory) else { break }
            let name = withUnsafeBytes(of: item.pointee.d_name) {
                String(decoding: $0.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
            }
            if !name.hasPrefix(".") { output.append(name) }
        }
        return output.sorted()
    }
}

struct Skill: Identifiable, Equatable, Sendable {
    let name: String
    let description: String
    let path: String
    let modelInvocable: Bool
    let userInvocable: Bool

    var id: String { path }
    // Keep the original path for persisted enablement and a separate
    // physical path to avoid following links introduced after discovery.
    private let source: String
    private let fallbackName: String

    fileprivate init?(_ url: URL, source: String, fallbackName: String, document: InstructionDocument) {
        let fields = document.fields
        let label = fields["name"].flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        guard label.count <= 128, !label.contains(where: \.isNewline) else { return nil }
        self.name = label
        self.path = url.path
        self.source = source
        self.fallbackName = fallbackName
        description = String((fields["description"] ?? "").prefix(512))
        // Unsupported values fail closed, including ambiguous YAML booleans.
        userInvocable = (fields["user-invocable"] ?? "true").lowercased() == "true"
        modelInvocable = (fields["disable-model-invocation"] ?? "false").lowercased() == "false"
            && Self.permitsImplicitUse(source)
    }

    private static func permitsImplicitUse(_ source: String) -> Bool {
        guard source.hasSuffix("/SKILL.md") else { return true }
        let policy = String(source.dropLast("SKILL.md".count)) + "agents/openai.yaml"
        if !FileManager.default.fileExists(atPath: policy) { return true }
        guard let text = InstructionDocument.read(policy) else { return false }
        for line in text.split(whereSeparator: \.isNewline) {
            let value = line.trimmingCharacters(in: .whitespaces)
            guard !value.hasPrefix("#"), value.contains("allow_implicit_invocation") else { continue }
            if value.components(separatedBy: "#")[0].trimmingCharacters(in: .whitespaces) != "allow_implicit_invocation: true" {
                return false
            }
        }
        return true
    }

    static func resolve(_ name: String, in skills: [Skill]) throws -> Skill {
        try lookup(name, in: skills.filter(\.modelInvocable))
    }

    fileprivate static func lookup(_ name: String, in skills: [Skill]) throws -> Skill {
        if let match = skills.first(where: { $0.path == name }) { return match }
        let matches = skills.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard let skill = matches.first else { throw ToolError.message("No enabled skill matches '\(name)'.") }
        guard matches.count == 1 else {
            let choices = matches.prefix(12).map(\.path).joined(separator: "\n")
            throw ToolError.message("Multiple skills match '\(name)'. Use the exact path instead:\n" + choices)
        }
        return skill
    }

    func read() -> String? {
        guard modelInvocable else { return nil }
        return current()?.text
    }

    fileprivate func current() -> (text: String, body: String)? {
        guard let text = InstructionDocument.read(source),
              let document = InstructionDocument(text),
              Skill(URL(fileURLWithPath: path), source: source, fallbackName: fallbackName, document: document) == self
        else { return nil }
        return (text, document.body)
    }
}

@MainActor
final class SkillStore: ObservableObject {
    @Published private(set) var skills: [Skill] = []
    @Published private(set) var disabled: Set<String> = []

    private let defaults: UserDefaults
    private let directoryOverride: URL?

    init(directory: URL? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.directoryOverride = directory
        if let values = defaults.stringArray(forKey: "disabledSkills") {
            disabled = Set(values)
        }
        reload()
    }

    var enabled: [Skill] {
        skills.filter { $0.modelInvocable && !disabled.contains($0.path) }
    }

    var directory: URL {
        if let directoryOverride { return directoryOverride }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("Talos/skills", isDirectory: true)
    }

    func reload(workspace: URL? = nil, extraDirectories: [URL] = []) {
        skills = discover(workspace: workspace, extraDirectories: extraDirectories)
    }

    func discover(workspace: URL?, extraDirectories: [URL]) -> [Skill] {
        var roots: [(url: URL, source: String, commands: Bool)] = []
        if let source = WorkspacePath.physicalPath(directory) { roots.append((directory, source, false)) }
        if let workspace, let source = WorkspacePath.physicalPath(workspace) {
            for folder in [".talos/skills", ".agents/skills", ".claude/skills", ".claude/commands"] {
                roots.append((workspace.appendingPathComponent(folder), source + "/" + folder, folder == ".claude/commands"))
            }
        }
        for plugin in extraDirectories {
            if let source = WorkspacePath.physicalPath(plugin) { roots.append((plugin, source, false)) }
        }
        var found: [Skill] = []
        var seen = Set<String>()
        for root in roots where seen.insert(root.source).inserted {
            for name in InstructionDocument.entries(in: root.source) {
                if root.commands && !name.hasSuffix(".md") { continue }
                let relative = root.commands ? name : name + "/SKILL.md"
                let source = root.source + "/" + relative
                guard let text = InstructionDocument.read(source, metadataOnly: true),
                      let document = InstructionDocument(text),
                      let skill = Skill(root.url.appendingPathComponent(relative), source: source,
                                        fallbackName: root.commands ? String(name.dropLast(3)) : name,
                                        document: document) else { continue }
                found.append(skill)
            }
        }
        return found.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
        }
    }

    /// /skill "multiword name" task text. This returns a user prompt, never
    /// another slash command. No shell expansion or tool authorization occurs.
    func invocation(_ body: String) throws -> String {
        let input = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let usage = ToolError.message("Use /skill <name> [task]. Quote names that contain spaces.")
        guard let first = input.first else { throw usage }
        let name: String
        let tail: Substring
        if first == "\"" || first == "'" {
            guard let end = input.dropFirst().firstIndex(of: first) else { throw usage }
            name = String(input[input.index(after: input.startIndex)..<end])
            tail = input[input.index(after: end)...]
            guard tail.first?.isWhitespace != false else { throw usage }
        } else {
            let token = input.prefix(while: { !$0.isWhitespace })
            name = String(token)
            tail = input[token.endIndex...]
        }
        guard !name.isEmpty else { throw usage }
        let arguments = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        let available = skills.filter { $0.userInvocable && !disabled.contains($0.path) }
        let skill = try Skill.lookup(name, in: available)
        guard let template = skill.current()?.body, !template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolError.message("Skill instructions changed or are unavailable. Reload skills before trying again.")
        }

        // Bound expansion before allocating substituted text, including a
        // template repeating $ARGUMENTS many times.
        let maximum = 256 * 1024
        let marker = "$ARGUMENTS"
        let parts = template.components(separatedBy: marker)
        let copies = max(1, parts.count - 1)
        guard arguments.utf8.count <= (maximum - template.utf8.count) / copies else {
            throw ToolError.message("Skill and arguments exceed 256 KiB.")
        }
        let text = parts.count > 1 ? parts.joined(separator: arguments)
            : template + (arguments.isEmpty ? "" : "\n\nTask:\n" + arguments)
        return "Use the \(skill.name) skill for this request.\n\n" + text
    }

    func setEnabled(_ skill: Skill, _ enabled: Bool) {
        if enabled {
            disabled.remove(skill.path)
        } else {
            disabled.insert(skill.path)
        }
        defaults.set(Array(disabled), forKey: "disabledSkills")
    }

    func openFolder() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    func createStarter() {
        defer { openFolder() }
        let body = """
        ---
        name: Example Skill
        description: A short description of when the model should use this skill.
        ---

        # Example Skill

        Replace this with reusable instructions, checklists, or project conventions.
        The model sees this text only when it calls `read_skill`.
        """
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let root = WorkspacePath.physicalPath(directory) else { return }
            let base = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard base >= 0 else { return }
            defer { close(base) }
            guard mkdirat(base, "example-skill", 0o755) == 0 || errno == EEXIST else { return }
            let fd = openat(base, "example-skill/SKILL.md",
                            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
            guard fd >= 0 else { return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: Data(body.utf8))
        } catch {
            /* The folder can be opened manually if creation fails. */
        }
    }
}
