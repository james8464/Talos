import Foundation

struct FileNode: Identifiable, Hashable, Sendable {
    let url: URL
    let isDirectory: Bool
    var children: [FileNode]?

    var id: String { url.path }
}

enum ProjectFileTree {
    static let skippedNames: Set<String> = [
        ".git", ".build", "node_modules", "DerivedData", ".DS_Store",
        ".talos-runtime", ".simplexai-runtime",
    ]

    static func build(root: URL, maxDepth: Int = 5, maxEntries: Int = 2500) -> [FileNode] {
        var count = 0
        return children(of: root, depth: 0, maxDepth: maxDepth, maxEntries: maxEntries, count: &count)
    }

    private static func children(
        of directory: URL,
        depth: Int,
        maxDepth: Int,
        maxEntries: Int,
        count: inout Int
    ) -> [FileNode] {
        guard depth < maxDepth, count < maxEntries else { return [] }
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else {
            return []
        }

        let sorted = urls
            .filter { !skippedNames.contains($0.lastPathComponent) }
            .sorted { lhs, rhs in
                let lhsDirectory = (try? lhs.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let rhsDirectory = (try? rhs.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if lhsDirectory != rhsDirectory { return lhsDirectory }
                return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
            }

        var nodes: [FileNode] = []
        for url in sorted {
            guard count < maxEntries else { break }
            count += 1
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory {
                nodes.append(FileNode(
                    url: url,
                    isDirectory: true,
                    children: children(
                        of: url,
                        depth: depth + 1,
                        maxDepth: maxDepth,
                        maxEntries: maxEntries,
                        count: &count
                    )
                ))
            } else {
                nodes.append(FileNode(url: url, isDirectory: false, children: nil))
            }
        }
        return nodes
    }

    static func relativePath(of url: URL, in root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path == rootPath || path.hasPrefix(rootPath + "/") else { return path }
        return String(path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

enum DocumentWriter {
    static let formats = ["md", "txt", "html", "csv", "json", "rtf", "docx"]

    static func create(
        name: String,
        format: String,
        content: String,
        in workspace: URL
    ) throws -> URL {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ToolError.message("Give the file a name.")
        }
        let ext = format.lowercased()
        guard !ext.contains("/"), !ext.contains("\0") else {
            throw ToolError.message("Invalid document format.")
        }
        let fileName = (trimmed as NSString).lastPathComponent.contains(".") ? trimmed : "\(trimmed).\(ext)"
        let url = workspace.appendingPathComponent(fileName).standardizedFileURL
        guard !trimmed.hasSuffix("/"), url != workspace.standardizedFileURL,
              WorkspacePath.contains(url, in: workspace) else {
            throw ToolError.message("New files must stay inside the project folder.")
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // Stage beside the destination. moveItem fails if another writer
        // already created that path, including while textutil was converting.
        let staging = url.deletingLastPathComponent().appendingPathComponent(".talos-\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: staging) }
        switch ext {
        case "rtf", "docx":
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("talos-doc-\(UUID().uuidString).txt")
            try content.write(to: temp, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: temp) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
            process.arguments = ["-convert", ext, "-output", staging.path, temp.path]
            let pipe = Pipe()
            process.standardError = pipe
            try process.run()
            let diagnostics = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let error = String(decoding: diagnostics, as: UTF8.self)
                throw ToolError.message(error.isEmpty ? "textutil could not create the document." : error)
            }
        default:
            try content.write(to: staging, atomically: true, encoding: .utf8)
        }
        try FileManager.default.moveItem(at: staging, to: url)
        return url
    }
}
