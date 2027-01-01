import AppKit

enum ProjectPreview {
    case image(NSImage)
    case text(String)
    case unavailable

    nonisolated static func load(_ url: URL, root: URL) -> Self {
        guard WorkspacePath.contains(url, in: root),
              let attributes = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              attributes.isRegularFile == true, let size = attributes.fileSize,
              size <= 10_000_000, let handle = try? FileHandle(forReadingFrom: url) else { return .unavailable }
        defer { try? handle.close() }
        // EOF before any bytes is reported as nil, including for a new empty file.
        guard let bytes = try? (handle.read(upToCount: size + 1) ?? Data()), bytes.count == size else { return .unavailable }
        if bytes.isEmpty { return .text("") }
        if let image = NSImage(data: bytes) { return .image(image) }
        if bytes.count <= 500_000, let text = String(data: bytes, encoding: .utf8) { return .text(text) }
        return .unavailable
    }
}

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
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return []
        }

        let sorted = urls.compactMap { url -> (url: URL, isDirectory: Bool)? in
            guard !skippedNames.contains(url.lastPathComponent),
                  let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  info.isSymbolicLink == false else { return nil }
            return (url, info.isDirectory == true)
        }.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
        }

        var nodes: [FileNode] = []
        for (url, isDirectory) in sorted {
            guard count < maxEntries else { break }
            count += 1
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

    static func insertingReference(to url: URL, in root: URL, draft: String) -> String? {
        // Revalidate at insertion. The on-screen index can outlive a file rename or replacement.
        let file = URL(fileURLWithPath: url.path, isDirectory: false)
        let path = relativePath(of: file, in: root)
        guard !path.isEmpty, !path.hasPrefix("/"), WorkspacePath.contains(file, in: root),
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink == false else { return nil }
        let separator = draft.isEmpty || draft.last?.isWhitespace == true ? "" : " "
        return draft + separator + String(reflecting: path)
    }
}

/// A local, names-only index scoped to one browser sheet. The outline's depth
/// and node limits are for rendering and would silently miss deeply nested files.
actor ProjectFileSearch {
    struct Results: Sendable {
        let paths: [String]
        let partial: Bool
        let hasMore: Bool
    }

    private let maxEntries: Int
    private var indexedRoot: URL?
    private var entries: [(path: String, folded: String)] = []
    private var partial = false

    init(maxEntries: Int = 100_000) {
        self.maxEntries = maxEntries
    }

    func results(in root: URL, matching query: String, limit: Int = 100) throws -> Results {
        let needle = Self.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty, limit > 0 else {
            return Results(paths: [], partial: false, hasMore: false)
        }
        if indexedRoot != root { try index(root) }
        // Keep only the best matches from each rank, even for single-letter queries.
        var buckets = Array(repeating: [String](), count: 4)
        var count = 0
        for (path, folded) in entries {
            try Task.checkCancellation()
            guard folded.contains(needle) else { continue }
            let start = folded.lastIndex(of: "/").map { folded.index(after: $0) } ?? folded.startIndex
            let name = folded[start...]
            let rank: Int
            if name == needle || folded == needle { rank = 0 }
            else if name.hasPrefix(needle) { rank = 1 }
            else if name.contains(needle) { rank = 2 }
            else { rank = 3 }
            if buckets[rank].count < limit { buckets[rank].append(path) }
            count += 1
        }
        return Results(paths: Array(buckets.joined().prefix(limit)), partial: partial, hasMore: count > limit)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    private func index(_ root: URL) throws {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        var incomplete = false
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in incomplete = true; return true }
        ) else { throw CocoaError(.fileReadNoPermission) }
        var files: [(path: String, folded: String)] = []
        var visited = 0
        for case let url as URL in walker {
            try Task.checkCancellation()
            guard visited < maxEntries else { incomplete = true; break }
            visited += 1
            if ProjectFileTree.skippedNames.contains(url.lastPathComponent) {
                walker.skipDescendants()
                continue
            }
            guard let info = try? url.resourceValues(forKeys: keys) else {
                incomplete = true
                walker.skipDescendants()
                continue
            }
            guard info.isSymbolicLink == false else {
                walker.skipDescendants()
                continue
            }
            guard info.isRegularFile == true else { continue }
            let path = url.pathComponents.suffix(walker.level).joined(separator: "/")
            files.append((path, Self.fold(path)))
        }
        entries = files.sorted { $0.path < $1.path }
        partial = incomplete
        indexedRoot = root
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
