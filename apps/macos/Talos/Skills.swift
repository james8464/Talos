import Darwin
import Foundation
import AppKit

struct Skill: Identifiable, Equatable, Sendable {
    let name: String
    let description: String
    let path: String

    var id: String { path }
    // Keep the original path for persisted enablement, but never resolve a
    // previously discovered skill through a newly introduced symlink.
    fileprivate let source: String

    func read() -> String? {
        Self.read(source, metadataOnly: false)
    }

    fileprivate static func read(_ source: String, metadataOnly: Bool) -> String? {
        let fd = open(source, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        let limit = 256 * 1024
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= limit,
              let data = try? handle.read(upToCount: metadataOnly ? 16_384 : limit + 1),
              data.count <= limit else { return nil }
        if metadataOnly { return String(decoding: data, as: UTF8.self) }
        return String(data: data, encoding: .utf8)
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
        skills.filter { !disabled.contains($0.path) }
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
        var roots: [(URL, String)] = []
        if let source = WorkspacePath.physicalPath(directory) { roots.append((directory, source)) }
        if let workspace, let source = WorkspacePath.physicalPath(workspace) {
            roots.append((workspace.appendingPathComponent(".talos/skills"), source + "/.talos/skills"))
        }
        for plugin in extraDirectories {
            if let source = WorkspacePath.physicalPath(plugin) { roots.append((plugin, source)) }
        }
        var found: [Skill] = []
        for (root, sourceRoot) in roots {
            let fd = open(sourceRoot, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard fd >= 0 else { continue }
            guard let directory = fdopendir(fd) else { close(fd); continue }
            defer { closedir(directory) }
            // Enumerate a bounded number of entries even in a very large project.
            var inspected = 0
            while inspected < 512, let item = readdir(directory) {
                inspected += 1
                let name = withUnsafeBytes(of: item.pointee.d_name) {
                    String(decoding: $0.prefix(Int(item.pointee.d_namlen)), as: UTF8.self)
                }
                guard !name.hasPrefix(".") else { continue }
                let relative = name + "/SKILL.md"
                let source = sourceRoot + "/" + relative
                if let skill = parse(root.appendingPathComponent(relative), source: source, fallbackName: name) {
                    found.append(skill)
                }
            }
        }
        return found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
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
        let folder = directory.appendingPathComponent("example-skill", isDirectory: true)
        let file = folder.appendingPathComponent("SKILL.md")
        guard !FileManager.default.fileExists(atPath: file.path) else {
            openFolder()
            return
        }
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
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try body.write(to: file, atomically: true, encoding: .utf8)
            reload()
            openFolder()
        } catch {
            /* The folder can be opened manually if creation fails. */
        }
    }

    private func parse(_ url: URL, source: String, fallbackName: String) -> Skill? {
        guard let text = Skill.read(source, metadataOnly: true) else { return nil }
        var name = fallbackName
        var description = ""
        if text.hasPrefix("---") {
            let parts = text.components(separatedBy: "---")
            if parts.count > 2 {
                let frontmatter = parts[1]
                for line in frontmatter.split(separator: "\n") {
                    let pair = line.split(separator: ":", maxSplits: 1).map(String.init)
                    guard pair.count == 2 else { continue }
                    let key = pair[0].trimmingCharacters(in: .whitespaces)
                    let value = pair[1]
                        .trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    if key == "name", !value.isEmpty { name = value }
                    if key == "description" { description = value }
                }
            }
        }
        return Skill(name: String(name.prefix(128)), description: String(description.prefix(512)),
                     path: url.path, source: source)
    }
}
