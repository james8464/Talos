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

    static func load(in workspace: URL) -> String? {
        guide(in: workspace)?.prompt
    }

    static func source(in workspace: URL) -> URL? {
        guide(in: workspace)?.source
    }

    private static func guide(in workspace: URL) -> Guide? {
        if let local = first(in: workspace, names: names) { return local }
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return first(in: support, names: ["Talos/AGENTS.md"])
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
        // Prefer the closest instructions when clipping a deep tree.
        while !components.isEmpty && remaining > 0 {
            let prefix = components.joined(separator: "/") + "/"
            if let guide = first(in: root, names: names.map({ prefix + $0 })) {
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
