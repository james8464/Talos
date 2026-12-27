import Darwin
import Foundation

enum ProjectInstructions {
    private static let names = [
        "AGENTS.override.md", "AGENTS.md", ".talos/AGENTS.md", "CLAUDE.md", ".claude/CLAUDE.md"
    ]

    private struct Guide {
        let source: URL
        let text: String

        var prompt: String { "Project instructions from \(source.path):\n\(text)" }
    }

    private static var supportDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    static func load(in workspace: URL, support: URL? = supportDirectory) -> String? {
        let prompts = guides(in: workspace, support: support).map(\.prompt)
        guard !prompts.isEmpty else { return nil }
        return prompts.joined(separator: "\n\nThe following workspace instructions take precedence within this project.\n")
    }

    static func source(in workspace: URL) -> URL? {
        sources(in: workspace).last
    }

    static func sources(in workspace: URL, support: URL? = supportDirectory) -> [URL] {
        guides(in: workspace, support: support).map(\.source)
    }

    /// Keep the original 30,000-character budget for the combined guide text.
    /// Never walk above a selected folder to look for parent repositories.
    private static func guides(in workspace: URL, support: URL?) -> [Guide] {
        let local = first(in: workspace, names: names)
        let remaining = 30_000 - (local?.text.count ?? 0)
        guard remaining > 2, let support,
              let personal = first(in: support, names: ["Talos/AGENTS.override.md", "Talos/AGENTS.md"]),
              personal.text != local?.text else { return [local].compactMap { $0 } }
        guard let local else { return [personal] }
        let text = personal.text.count <= remaining ? personal.text
            : String(personal.text.prefix(remaining - 2)) + "\n…"
        return [Guide(source: personal.source, text: text), local]
    }

    /// The root guide is already in the prompt. Only include instructions for
    /// the directory being inspected and its ancestors below that root.
    static func nested(in directory: URL, workspace: URL) -> String {
        let root = WorkspacePath.canonical(workspace)
        let target = WorkspacePath.canonical(directory)
        guard WorkspacePath.contains(target, in: root) else { return "" }
        var components = Array(target.pathComponents.dropFirst(root.pathComponents.count))
        var remaining = 8_000
        var prompts = [String]()
        var seen = Set<String>()
        // Prefer the closest instructions when clipping a deep tree.
        while !components.isEmpty && remaining > 0 {
            let prefix = components.joined(separator: "/") + "/"
            if let guide = first(in: root, names: names.map({ prefix + $0 })),
               seen.insert(guide.text).inserted {
                let prompt = guide.prompt
                prompts.append(String(prompt.prefix(remaining)) + (prompt.count > remaining ? "\n…" : ""))
                remaining -= prompt.count
            }
            components.removeLast()
        }
        guard !prompts.isEmpty else { return "" }
        return "\n\nDirectory instructions apply only within their subtrees. Closer instructions take precedence.\n"
            + prompts.reversed().joined(separator: "\n\n")
    }

    private static func first(in directory: URL, names: [String]) -> Guide? {
        let base = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard base >= 0 else { return nil }
        defer { close(base) }
        for name in names {
            let url = directory.appendingPathComponent(name)
            // Reject symlinks anywhere below the trusted directory, including
            // .talos and .claude. Nonblocking open avoids waiting on FIFOs.
            let fd = openat(base, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard fd >= 0 else { continue }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  let data = try? handle.read(upToCount: 120_001) else { continue }
            // Look ahead one byte to avoid clipping inside a UTF-8 scalar.
            var end = min(120_000, data.count)
            while end > 0 && end < data.count && data[end] & 0xc0 == 0x80 { end -= 1 }
            guard let text = String(data: data.prefix(end), encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let clipped = text.count > 30_000 || info.st_size > end
            return Guide(source: url, text: String(text.prefix(30_000)) + (clipped ? "\n…" : ""))
        }
        return nil
    }
}
