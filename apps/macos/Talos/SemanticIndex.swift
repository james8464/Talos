import Foundation
import NaturalLanguage
import CryptoKit
import Darwin

struct SemanticChunk: Sendable {
    let path: String
    let startLine: Int
    let endLine: Int
    let text: String
    let vector: [Float]
    let tokens: Set<String>
    let pathTokens: Set<String>
    let basenameTokens: Set<String>
    let declarations: [Set<String>]
}

struct SemanticHit: Sendable {
    let path: String
    let startLine: Int
    let endLine: Int
    let score: Double
    let text: String
}

struct SemanticIndexStatus: Sendable {
    let workspace: String
    let files: Int
    let chunks: Int
    let cachedFiles: Int
    let builtAt: Date?
    let embedding: String
    let isStale: Bool
}

enum SemanticIndexError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        }
    }
}

/// Local semantic search over the workspace using averaged Apple on-device word
/// embeddings. No network service, model download, or API key is involved.
///
/// Data flow, privacy, performance, fallbacks, and limits are documented in
/// `SEMANTIC_INDEX.md` at the repository root.
actor SemanticIndex {
    static let shared = SemanticIndex()

    // Ranking weights. Lexical matching blends token coverage with inverse
    // document frequency so rare terms outweigh ubiquitous ones.
    private static let cosineWeight = 0.40
    private static let lexicalWeight = 0.35
    private static let fileWeight = 0.08
    private static let pathWeight = 0.05
    private static let basenameWeight = 0.12
    private static let declarationWeight = 0.10

    /// A same-length replacement can retain its modification time. Include
    /// the inode and nanosecond change time for both memory and disk caches.
    private struct FileStamp: Codable, Equatable, Sendable {
        let inode: UInt64
        let changed: Int
        let nanoseconds: Int
        let size: Int

        init(_ info: stat) {
            inode = info.st_ino
            changed = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
            size = Int(info.st_size)
        }
    }

    private struct WorkspaceIndex {
        var chunks: [SemanticChunk]
        var files: [String: FileStamp]
        var builtAt: Date
        let fileTokens: [String: Set<String>]
        var cachedFiles: Int

        func status(workspace: String, embedding: String, stale: Bool = false) -> SemanticIndexStatus {
            SemanticIndexStatus(workspace: workspace, files: fileTokens.count, chunks: chunks.count,
                                cachedFiles: cachedFiles, builtAt: builtAt, embedding: embedding, isStale: stale)
        }
    }

    private struct CachedChunk: Codable {
        let startLine: Int
        let endLine: Int
        let text: String
        let vector: [Float]
    }

    private struct CachedFile: Codable {
        let stamp: FileStamp
        let chunks: [CachedChunk]
    }

    private struct DiskCache: Codable {
        let version: Int
        let files: [String: CachedFile]
    }

    private var indexes: [String: WorkspaceIndex] = [:]
    private let cacheOverride: URL?

    init(cacheDirectory: URL? = nil) {
        cacheOverride = cacheDirectory
    }

    private let embedding = NLEmbedding.wordEmbedding(for: .english)
    private let supportedExtensions: Set<String> = [
        "swift", "m", "mm", "c", "h", "cc", "cpp", "cxx", "hpp", "hh",
        "py", "pyi", "js", "jsx", "ts", "tsx", "go", "rs", "java", "kt",
        "kts", "rb", "php", "cs", "sh", "zsh", "bash", "sql",
        "md", "txt", "json", "yaml", "yml", "toml", "html", "css", "xml",
    ]
    private let skippedDirectories: Set<String> = [
        ".git", ".build", "node_modules", "DerivedData", ".swiftpm", ".venv",
        "venv", "Pods", "vendor", "dist", "build", ".next", "__pycache__",
        ".gradle", "target", "coverage", "SemanticEval",
    ]

    func status(workspace: URL) async -> SemanticIndexStatus {
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        guard embedding != nil else {
            return SemanticIndexStatus(
                workspace: root.path,
                files: 0,
                chunks: 0,
                cachedFiles: 0,
                builtAt: nil,
                embedding: "unavailable",
                isStale: false
            )
        }
        let key = root.path
        if let index = indexes[key] {
            let stale = (try? needsRebuild(candidateFiles(in: root), index: index)) ?? true
            return index.status(workspace: key, embedding: Self.embeddingName(embedding), stale: stale)
        }
        return SemanticIndexStatus(
            workspace: key,
            files: 0,
            chunks: 0,
            cachedFiles: 0,
            builtAt: nil,
            embedding: Self.embeddingName(embedding),
            isStale: false
        )
    }

    func rebuild(workspace: URL) async throws -> SemanticIndexStatus {
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        return try build(root: root, force: true).status(workspace: root.path, embedding: Self.embeddingName(embedding))
    }

    func search(
        query: String,
        workspace: URL,
        pathPrefix: String? = nil,
        limit: Int = 8
    ) async throws -> (hits: [SemanticHit], status: SemanticIndexStatus) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SemanticIndexError.message("search_codebase requires a query.")
        }
        guard let embedding else {
            throw SemanticIndexError.message(
                "On-device word embeddings are unavailable for this language. Use search_files instead."
            )
        }
        guard let queryVector = Self.embeddingVector(for: trimmed, embedding: embedding) else {
            throw SemanticIndexError.message("Could not embed the query.")
        }
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        let key = root.path
        let scope = pathPrefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !scope.contains("\0") else { throw SemanticIndexError.message("Invalid search path.") }
        let target = scope.isEmpty ? root : (scope.hasPrefix("/") ? URL(fileURLWithPath: scope)
            : root.appendingPathComponent(scope)).resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = key == "/" ? "/" : key + "/"
        guard target.path == key || target.path.hasPrefix(rootPrefix) else {
            throw SemanticIndexError.message("Search paths must be inside the selected workspace.")
        }
        let prefix = target.path == key ? "" : String(target.path.dropFirst(rootPrefix.count))
        let descendant = prefix + "/"
        func inScope(_ path: String) -> Bool {
            prefix.isEmpty || path == prefix || path.hasPrefix(descendant)
        }
        let index = try build(root: root, force: false)
        let queryFloats = queryVector
        let queryTokens = Self.tokens(trimmed)
        let exactTerms = Self.exactTerms(in: trimmed)
        let componentNames = Self.explicitComponentNames(in: trimmed)

        // File-level corpus statistics. Rare query terms should matter more than
        // words that appear in most files ("model", "session", "settings").
        let fileTokens = index.fileTokens
        var documentFrequency: [String: Int] = [:]
        var fileCount = 0
        for (path, tokens) in fileTokens where inScope(path) {
            fileCount += 1
            for token in queryTokens where tokens.contains(token) {
                documentFrequency[token, default: 0] += 1
            }
        }
        fileCount = max(fileCount, 1)
        func idf(_ token: String) -> Double {
            log(1.0 + Double(fileCount) / Double(1 + (documentFrequency[token] ?? 0)))
        }
        func matches(_ query: String, _ document: String) -> Bool {
            document == query
                || (query.count >= 4 && document.count >= 4
                    && (document.hasPrefix(query) || query.hasPrefix(document)))
        }
        let queryWeights = Dictionary(uniqueKeysWithValues: queryTokens.map { ($0, idf($0)) })
        let totalWeight = queryWeights.values.reduce(0, +)

        // Compute both signals together, checking the hash table before
        // falling back to a prefix scan. Query tokens are already unique.
        func coverage(_ document: Set<String>) -> (fraction: Double, weighted: Double) {
            guard !queryTokens.isEmpty, totalWeight > 0 else { return (0, 0) }
            var count = 0, weight = 0.0
            for (term, value) in queryWeights {
                if document.contains(term) || (term.count >= 4 && document.contains(where: { matches(term, $0) })) {
                    count += 1
                    weight += value
                }
            }
            return (Double(count) / Double(queryTokens.count), weight / totalWeight)
        }

        let prioritizeTests = !queryTokens.isDisjoint(with: Self.testQueryTerms)
        let idfBlend = 0.25
        var fileSignals: [String: (lexical: Double, path: Double, basename: Double, scale: Double)] = [:]
        var bestByPath: [String: (score: Double, chunk: SemanticChunk)] = [:]
        for chunk in index.chunks where inScope(chunk.path) {
            try Task.checkCancellation()
            let signals: (lexical: Double, path: Double, basename: Double, scale: Double)
            if let existing = fileSignals[chunk.path] {
                signals = existing
            } else {
                let file = URL(fileURLWithPath: chunk.path)
                let basename = file.deletingPathExtension().lastPathComponent.lowercased()
                let exactNameBoost: Double
                if componentNames.contains(basename) {
                    exactNameBoost = 0.30
                } else {
                    exactNameBoost = Self.filenameBoost(basename, query: exactTerms)
                }
                signals = (
                    coverage(fileTokens[chunk.path] ?? []).weighted,
                    coverage(chunk.pathTokens).fraction,
                    Self.basenameWeight * coverage(chunk.basenameTokens).fraction + exactNameBoost,
                    Self.sourceWeight(for: file, prioritizeTests: prioritizeTests)
                )
                fileSignals[chunk.path] = signals
            }
            let cosine = Self.cosine(queryFloats, chunk.vector)
            let coverageSignals = coverage(chunk.tokens)
            let lexical = (1 - idfBlend) * coverageSignals.fraction + idfBlend * coverageSignals.weighted
            let declarationBoost = Self.declarationScore(chunk.declarations, query: queryTokens)
            let score = (
                Self.cosineWeight * cosine
                + Self.lexicalWeight * lexical
                + Self.fileWeight * signals.lexical
                + Self.pathWeight * signals.path
                + signals.basename
                + Self.declarationWeight * declarationBoost
            ) * signals.scale
            if let current = bestByPath[chunk.path], current.score >= score { continue }
            bestByPath[chunk.path] = (score, chunk)
        }

        // Keep a bounded list of winners rather than sorting every matching file.
        let count = min(max(limit, 1), 25)
        var top: [(score: Double, chunk: SemanticChunk)] = []
        top.reserveCapacity(count)
        for candidate in bestByPath.values {
            let slot = top.firstIndex {
                candidate.score > $0.score
                    || (candidate.score == $0.score && candidate.chunk.path < $0.chunk.path)
            } ?? top.endIndex
            guard slot < count else { continue }
            if top.count == count { top.removeLast() }
            top.insert(candidate, at: slot)
        }
        let hits = top
            .map { item in
                SemanticHit(
                    path: item.chunk.path,
                    startLine: item.chunk.startLine,
                    endLine: item.chunk.endLine,
                    score: item.score,
                    text: item.chunk.text
                )
            }
        return (hits, index.status(workspace: key, embedding: Self.embeddingName(embedding)))
    }

    /// Infer direct neighbors from exact file stems in indexed source. This
    /// avoids rescanning the workspace and never follows a path in source text.
    /// References can occur in comments, so report these as hints.
    func related(workspace: URL, path: String, limit: Int) throws -> String {
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        let index = try build(root: root, force: false)
        let relative = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
        guard index.fileTokens[relative] != nil else {
            throw SemanticIndexError.message("Choose an indexed workspace-relative source file.")
        }
        let paths = index.fileTokens.keys.sorted()
        let hints = try Self.neighbors(path: relative, paths: paths, chunks: index.chunks, limit: limit)
        return hints.isEmpty ? "No unambiguous filename references found." :
            "Possible dependencies from indexed text. Verify them in source.\n" + hints.joined(separator: "\n")
    }

    static func neighbors(path: String, paths: [String], chunks: [SemanticChunk], limit: Int) throws -> [String] {
        func stem(_ file: String) -> String { ((file as NSString).lastPathComponent as NSString).deletingPathExtension }
        let byStem = Dictionary(grouping: paths, by: stem)
        let target = stem(path)
        var results = Set<String>()
        let bound = min(max(1, limit), 50)
        for chunk in chunks {
            try Task.checkCancellation()
            if chunk.path == path {
                for symbol in chunk.text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }) {
                    guard let match = byStem[String(symbol)], match.count == 1, match[0] != path else { continue }
                    results.insert("References: " + match[0])
                }
            } else if byStem[target]?.count == 1, chunk.text.contains(target),
                      chunk.text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }).contains(Substring(target)) {
                results.insert("Referenced by: " + chunk.path)
            }
        }
        return Array(results.sorted().prefix(bound))
    }

    private static let cacheVersion = 5
    private static let maximumFileSize = 300_000
    private static let maximumChunksPerFile = 160

    private func build(root: URL, force: Bool) throws -> WorkspaceIndex {
        guard let embedding else {
            throw SemanticIndexError.message(
                "On-device word embeddings are unavailable. Use search_files instead."
            )
        }
        let key = root.path
        let candidates = try candidateFiles(in: root)
        let previous = force ? nil : indexes[key]
        if let previous, !needsRebuild(candidates, index: previous) { return previous }
        let folder = open(key, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { throw SemanticIndexError.message("Cannot open the workspace.") }
        defer { close(folder) }

        // Retain lexical tokens and declarations as well as embeddings when
        // a different file changed. Only a cold launch needs the disk cache.
        let cachedEntries = force || previous != nil ? [:] : loadCache(for: key)
        let kept = Dictionary(grouping: previous?.chunks ?? [], by: \.path)
        var chunks: [SemanticChunk] = []
        var files: [String: FileStamp] = [:]
        var fileTokens: [String: Set<String>] = [:]
        var diskEntries: [String: CachedFile] = [:]
        var reusedFiles = 0

        for (relative, stamp) in candidates {
            try Task.checkCancellation()
            let fileChunks: [SemanticChunk]
            if let previous, previous.files[relative] == stamp {
                fileChunks = kept[relative] ?? []
                fileTokens[relative] = previous.fileTokens[relative]
                if !fileChunks.isEmpty { reusedFiles += 1 }
            } else if let cached = cachedEntries[relative], cached.stamp == stamp,
                      cached.chunks.allSatisfy({ $0.vector.count == embedding.dimension }) {
                let pathTokens = Self.tokens(relative)
                let basenameTokens = Self.tokens(root.appendingPathComponent(relative).deletingPathExtension().lastPathComponent)
                fileChunks = cached.chunks.map { chunk in
                    SemanticChunk(
                        path: relative, startLine: chunk.startLine, endLine: chunk.endLine,
                        text: chunk.text, vector: chunk.vector,
                        tokens: Self.tokens(relative + "\n" + chunk.text),
                        pathTokens: pathTokens, basenameTokens: basenameTokens,
                        declarations: Self.declarations(chunk.text)
                    )
                }
                if !fileChunks.isEmpty { reusedFiles += 1 }
            } else {
                guard let data = readFile(relative, in: folder, stamp: stamp) else { continue }
                if !data.contains(0), let text = String(data: data, encoding: .utf8), !text.isEmpty {
                    fileChunks = chunk(text: text, path: relative, embedding: embedding)
                } else {
                    fileChunks = []
                }
            }
            chunks.append(contentsOf: fileChunks)
            files[relative] = stamp
            if fileTokens[relative] == nil, !fileChunks.isEmpty {
                fileTokens[relative] = fileChunks.reduce(into: Set<String>()) { $0.formUnion($1.tokens) }
            }
            diskEntries[relative] = CachedFile(stamp: stamp, chunks: fileChunks.map {
                CachedChunk(startLine: $0.startLine, endLine: $0.endLine, text: $0.text, vector: $0.vector)
            })
        }
        try Task.checkCancellation()
        let index = WorkspaceIndex(chunks: chunks, files: files, builtAt: Date(),
                                   fileTokens: fileTokens, cachedFiles: reusedFiles)
        indexes[key] = index
        saveCache(diskEntries, for: key)
        return index
    }

    private func readFile(_ path: String, in directory: Int32, stamp: FileStamp) -> Data? {
        let fd = openat(directory, path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              FileStamp(info) == stamp else { return nil }
        do {
            let data = try handle.read(upToCount: stamp.size + 1) ?? Data()
            guard data.count == stamp.size, fstat(fd, &info) == 0,
                  FileStamp(info) == stamp else { return nil }
            return data
        } catch { return nil }
    }

    private var cacheDirectory: URL {
        if let cacheOverride { return cacheOverride }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support
            .appendingPathComponent("Talos", isDirectory: true)
            .appendingPathComponent("semantic-index", isDirectory: true)
    }

    private func cacheURL(for workspace: String) -> URL {
        let digest = SHA256.hash(data: Data(workspace.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return cacheDirectory.appendingPathComponent(digest + ".plist")
    }

    private func loadCache(for workspace: String) -> [String: CachedFile] {
        guard let data = try? Data(contentsOf: cacheURL(for: workspace)),
              let cache = try? PropertyListDecoder().decode(DiskCache.self, from: data),
              cache.version == Self.cacheVersion else {
            return [:]
        }
        return cache.files
    }

    private func saveCache(_ files: [String: CachedFile], for workspace: String) {
        let cache = DiskCache(version: Self.cacheVersion, files: files)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(cache) else { return }
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: cacheDirectory.path
            )
            let fileURL = cacheURL(for: workspace)
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
            // The cache is best-effort; a search still works without it.
        }
    }

    private func needsRebuild(_ files: [String: FileStamp], index: WorkspaceIndex) -> Bool {
        files != index.files
    }

    /// Query Git once per discovery pass, with the same ignored/untracked
    /// rules as list_files. Never broaden the search if discovery fails.
    private static func ignoredPaths(in root: URL) throws -> Set<String> {
        var ancestor = root
        while !FileManager.default.fileExists(atPath: ancestor.appendingPathComponent(".git").path) {
            guard ancestor.path != "/" else { return [] }
            ancestor.deleteLastPathComponent()
        }

        let process = Process()
        let pipe = Pipe()
        let failure = SemanticIndexError.message("Could not determine Git ignores. Check the repository or use search_files.")
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw failure }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.currentDirectoryURL = root
        process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin",
                               "GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1"]
        let profile = #"(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (literal "/dev/null") (literal "/dev/stdout") (literal "/dev/stderr"))"#
        process.arguments = ["-p", profile, "/usr/bin/git", "-c", "core.fsmonitor=false",
                             "ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory", "--", "."]
        process.standardOutput = pipe
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try? pipe.fileHandleForWriting.close()
        let deadline = ContinuousClock.now + .seconds(10)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw failure }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                guard data.count + count <= 2 * 1024 * 1024 else { throw failure }
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 && !process.isRunning {
                break
            } else if count < 0 && errno != EAGAIN && errno != EINTR {
                throw failure
            } else {
                usleep(2_000)
            }
        }
        guard process.terminationStatus == 0, data.isEmpty || data.last == 0,
              let text = String(data: data, encoding: .utf8) else { throw failure }
        return Set(text.split(separator: "\0").map(String.init))
    }

    private func candidateFiles(in root: URL) throws -> [String: FileStamp] {
        try Task.checkCancellation()
        let ignored = try Self.ignoredPaths(in: root)
        if ignored.contains("./") { return [:] }
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: [.skipsPackageDescendants]
        ) else { throw SemanticIndexError.message("Cannot enumerate the workspace.") }
        var files: [String: FileStamp] = [:]
        var visited = 0
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            visited += 1
            guard visited <= 100_000 else {
                throw SemanticIndexError.message("Workspace too large for semantic search. Use search_files instead.")
            }
            let relative = url.pathComponents.suffix(enumerator.level).joined(separator: "/")
            if skippedDirectories.contains(url.lastPathComponent) ||
                ignored.contains(relative) || ignored.contains(relative + "/") ||
                (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != false {
                enumerator.skipDescendants()
                continue
            }
            guard supportedExtensions.contains(url.pathExtension.lowercased()) else { continue }
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size >= 0, info.st_size <= Self.maximumFileSize else { continue }
            files[relative] = FileStamp(info)
            if files.count >= 700 { break }
        }
        return files
    }

    /// Plan the full file before embedding so the chunk budget never silently
    /// discards the tail of a long source file. Normal windows are 40 lines.
    static func chunkRanges(_ lines: [String]) -> [Range<Int>] {
        let lengths = lines.map { $0.count + 1 } // Include the separator between lines.
        let overlap = 10
        var step = max(30, (lines.count + maximumChunksPerFile - 1) / maximumChunksPerFile)
        while true {
            var ranges: [Range<Int>] = []
            var start = 0
            while start < lines.count, ranges.count < maximumChunksPerFile {
                let limit = min(start + step + overlap, lines.count)
                var end = start
                var remaining = 4_000 + 1 // The final line has no separator.
                while end < limit, lengths[end] <= remaining {
                    remaining -= lengths[end]
                    end += 1
                }
                if end == start {
                    start += 1 // A single oversized line cannot fit.
                    continue
                }
                ranges.append(start..<end)
                if end == lines.count { return ranges }
                start = min(start + step, end)
            }
            if start == lines.count || step >= lines.count { return ranges }
            // Dense regions shortened some windows. Widen the others and retry.
            step *= 2
        }
    }

    private func chunk(text: String, path: String, embedding: NLEmbedding) -> [SemanticChunk] {
        let lines = text.components(separatedBy: "\n")
        let pathTokens = Self.tokens(path)
        let basenameTokens = Self.tokens(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
        var chunks: [SemanticChunk] = []
        for range in Self.chunkRanges(lines) {
            let body = lines[range].joined(separator: "\n")
            // Keep tiny source files, but suppress short fragments of longer documents.
            let meaningful = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if (meaningful.count >= 40 && body.count >= 80) || text.utf8.count < 80,
               meaningful.contains(where: { $0.isLetter }),
               let vector = Self.embeddingVector(for: path + "\n" + String(body.prefix(1_500)), embedding: embedding) {
                chunks.append(SemanticChunk(
                    path: path,
                    startLine: range.lowerBound + 1,
                    endLine: range.upperBound,
                    text: meaningful,
                    vector: vector,
                    tokens: Self.tokens(path + "\n" + meaningful),
                    pathTokens: pathTokens,
                    basenameTokens: basenameTokens,
                    declarations: Self.declarations(meaningful)
                ))
            }
        }
        return chunks
    }

    static func embeddingName(_ embedding: NLEmbedding?) -> String {
        guard let embedding else { return "unavailable" }
        return "NLEmbedding.word · \(embedding.dimension)-d"
    }

    /// Word embeddings are averaged across the chunk. Unlike sentence
    /// embeddings, this is safe to call repeatedly, has no per-sentence neural
    /// inference cost, and keeps the first-ever index build in seconds.
    static func embeddingVector(for text: String, embedding: NLEmbedding) -> [Float]? {
        var sum = [Float](repeating: 0, count: embedding.dimension)
        var count = 0
        for token in embeddingTokens(text) {
            guard let vector = embedding.vector(for: token), vector.count == embedding.dimension else { continue }
            for index in vector.indices {
                sum[index] += Float(vector[index])
            }
            count += 1
        }
        guard count > 0 else { return nil }
        return sum.map { $0 / Float(count) }
    }

    static func embeddingTokens(_ text: String) -> [String] {
        var output: [String] = []
        var run = ""
        func add(_ raw: String) {
            let lowered = raw.lowercased()
            if lowered.count >= 2, lowered.contains(where: { $0.isLetter }) {
                output.append(lowered)
            }
        }
        func flush() {
            guard !run.isEmpty else { return }
            add(run)
            var piece = ""
            let characters = Array(run)
            for index in characters.indices {
                let character = characters[index]
                let previous = index > 0 ? characters[index - 1] : nil
                if character.isUppercase,
                   let previous,
                   previous.isLowercase || previous.isNumber,
                   !piece.isEmpty {
                    add(piece)
                    piece = ""
                }
                piece.append(character)
            }
            add(piece)
            run = ""
        }
        for character in text {
            if character.isLetter || character.isNumber {
                run.append(character)
            } else {
                flush()
            }
        }
        flush()
        return output
    }

    private static let stopWords: Set<String> = [
        "the", "and", "for", "with", "from", "this", "that", "into", "when",
        "where", "what", "which", "how", "are", "was", "were", "has", "have",
        "had", "can", "could", "should", "would", "use", "using", "used",
        "return", "self", "let", "var", "func", "struct", "class", "enum",
        "import", "public", "private", "static", "some", "any", "true",
        "false", "nil", "none", "new", "old", "get", "set", "init", "self",
        "then", "than", "their", "there", "they", "you", "your", "our",
        "not", "all", "out", "one", "two", "more", "most", "other", "also",
    ]

    private static let declarationPattern = try? NSRegularExpression(
        pattern: #"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|private|internal|fileprivate|open|static|final|override|mutating|nonisolated|convenience|required)\s+)*(?:func|struct|class|enum|actor|protocol|extension|init)\s+([A-Za-z_][A-Za-z0-9_]*)"#,
        options: [.anchorsMatchLines]
    )

    static func declarations(_ text: String) -> [Set<String>] {
        guard let regex = declarationPattern else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let name = Range(match.range(at: 1), in: text) else { return nil }
            return tokens(String(text[name]))
        }
    }

    /// A single symbol with several matching words is stronger evidence
    /// than unrelated declarations sharing a source window.
    static func declarationScore(_ declarations: [Set<String>], query: Set<String>) -> Double {
        guard !query.isEmpty else { return 0 }
        var strongest = 0
        for name in declarations {
            var matches = 0
            for token in query where name.contains(token) { matches += 1 }
            strongest = max(strongest, matches)
            if strongest == query.count { break }
        }
        let fraction = Double(strongest) / Double(query.count)
        return strongest >= 2 ? fraction + fraction * fraction : fraction
    }

    static func stem(_ token: String) -> String {
        var value = token
        for suffix in ["ations", "ation", "ings", "ing", "ions", "ion", "ers", "er", "ed", "es", "s"] {
            if value.hasSuffix(suffix), value.count - suffix.count >= 4 {
                value = String(value.dropLast(suffix.count))
                break
            }
        }
        if value.hasSuffix("e"), value.count >= 5 {
            value.removeLast()
        }
        return value
    }

    // A normalized token can be shared by "provider" and "providers". Only
    // apply an exact filename bonus to the actual words the user entered.
    static func exactTerms(in query: String) -> Set<String> {
        Set(query.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }
            .map(String.init).filter { $0.count >= 3 && !stopWords.contains($0) })
    }

    // Short module names (Git, MCP, LSP) are useful evidence too. Require an
    // matching query token and give these less weight than longer component names.
    static func filenameBoost(_ basename: String, query: Set<String>) -> Double {
        guard basename.count >= 3, query.contains(basename) else { return 0 }
        return basename.count >= 5 ? 0.10 : 0.05
    }

    static func explicitComponentNames(in query: String) -> Set<String> {
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }
        let references: Set<Substring> = ["in", "inside", "within", "from", "under", "via"]
        var names = Set<String>()
        for (index, word) in words.enumerated() where references.contains(word) {
            var next = index + 1
            if next < words.count, words[next] == "the" { next += 1 }
            if next < words.count, words[next].count >= 5 { names.insert(String(words[next])) }
        }
        return names
    }

    private static let testQueryTerms: Set<String> = [
        "test", "tests", "testing", "unittest", "xctest", "pytest", "jest", "fixture", "fixtures", "spec", "specs",
    ]
    private static let testDirectories: Set<String> = ["test", "tests", "__tests__", "spec", "specs"]

    static func sourceWeight(for file: URL, prioritizeTests: Bool) -> Double {
        if ["md", "txt", "rst"].contains(file.pathExtension.lowercased()) { return 0.80 }
        guard !prioritizeTests else { return 1 }
        let filename = file.deletingPathExtension().lastPathComponent
        let lower = filename.lowercased()
        let isTest = file.pathComponents.contains { testDirectories.contains($0.lowercased()) }
            || filename.hasSuffix("Tests") || filename.hasSuffix("Test")
            || lower.hasPrefix("test_") || lower.hasSuffix("_test")
            || lower.hasSuffix(".test") || lower.hasSuffix(".spec")
        return isTest ? 0.65 : 1
    }

    static func tokens(_ text: String) -> Set<String> {
        var output = Set<String>()
        var run = ""
        func add(_ raw: String) {
            let lowered = raw.lowercased()
            guard lowered.count >= 3, !stopWords.contains(lowered) else { return }
            // Preserve short identifiers while matching plurals and third-person
            // verbs whose three-letter stems fall below the general stemmer limit.
            if lowered.count == 4, lowered.hasSuffix("s"), !lowered.hasSuffix("ss") {
                let singular = String(lowered.dropLast())
                if !stopWords.contains(singular) { output.insert(singular) }
            }
            let stemmed = stem(lowered)
            if stemmed.count >= 3, !stopWords.contains(stemmed) {
                output.insert(stemmed)
            }
        }
        func flush() {
            guard !run.isEmpty else { return }
            add(run)
            var piece = ""
            let characters = Array(run)
            for index in characters.indices {
                let character = characters[index]
                let previous = index > 0 ? characters[index - 1] : nil
                let startsNewWord = character.isUppercase
                    && previous != nil
                    && (previous!.isLowercase || previous!.isNumber)
                if startsNewWord, !piece.isEmpty {
                    add(piece)
                    piece = ""
                }
                piece.append(character)
            }
            add(piece)
            run = ""
        }
        for character in text {
            if character.isLetter || character.isNumber {
                run.append(character)
            } else {
                flush()
            }
        }
        flush()
        return output
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        for index in a.indices {
            dot += a[index] * b[index]
            normA += a[index] * a[index]
            normB += b[index] * b[index]
        }
        let denominator = sqrt(normA) * sqrt(normB)
        return denominator == 0 ? 0 : Double(dot / denominator)
    }
}
