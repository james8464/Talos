import Foundation
import NaturalLanguage
import CryptoKit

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

    private struct FileState: Sendable {
        let modified: Date
        let size: Int
        let chunkCount: Int
    }

    private struct WorkspaceIndex {
        var chunks: [SemanticChunk]
        var files: [String: FileState]
        var builtAt: Date
        let fileTokens: [String: Set<String>]
        var cachedFiles: Int
    }

    private struct CachedChunk: Codable {
        let startLine: Int
        let endLine: Int
        let text: String
        let vector: [Float]
    }

    private struct CachedFile: Codable {
        let modified: Date
        let size: Int
        let chunks: [CachedChunk]
    }

    private struct DiskCache: Codable {
        let version: Int
        let files: [String: CachedFile]
    }

    private var indexes: [String: WorkspaceIndex] = [:]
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
            let stale = (try? await needsRebuild(root: root, index: index)) ?? true
            return SemanticIndexStatus(
                workspace: key,
                files: index.files.values.reduce(0) { $0 + ($1.chunkCount > 0 ? 1 : 0) },
                chunks: index.chunks.count,
                cachedFiles: index.cachedFiles,
                builtAt: index.builtAt,
                embedding: Self.embeddingName(embedding),
                isStale: stale
            )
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
        try await build(root: root, force: true)
        return await status(workspace: root)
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
        try await build(root: root, force: false)
        let key = root.path
        let index = indexes[key] ?? WorkspaceIndex(chunks: [], files: [:], builtAt: Date(), fileTokens: [:], cachedFiles: 0)
        let queryFloats = queryVector
        var prefix = pathPrefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if prefix.hasPrefix("./") { prefix.removeFirst(2) }
        if prefix == "." { prefix = "" }
        let queryTokens = Self.tokens(trimmed)
        let componentNames = Self.explicitComponentNames(in: trimmed)

        // File-level corpus statistics. Rare query terms should matter more than
        // words that appear in most files ("model", "session", "settings").
        let fileTokens = index.fileTokens
        var documentFrequency: [String: Int] = [:]
        var fileCount = 0
        for (path, tokens) in fileTokens where prefix.isEmpty || path.hasPrefix(prefix) {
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
        for chunk in index.chunks where prefix.isEmpty || chunk.path.hasPrefix(prefix) {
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
                    exactNameBoost = basename.count >= 5 && queryTokens.contains(basename) ? 0.10 : 0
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
        let status = SemanticIndexStatus(
            workspace: key,
            files: index.files.values.reduce(0) { $0 + ($1.chunkCount > 0 ? 1 : 0) },
            chunks: index.chunks.count,
            cachedFiles: index.cachedFiles,
            builtAt: index.builtAt,
            embedding: Self.embeddingName(embedding),
            isStale: false
        )
        return (Array(hits), status)
    }

    private static let cacheVersion = 2

    private func build(root: URL, force: Bool) async throws {
        guard let embedding else {
            throw SemanticIndexError.message(
                "On-device word embeddings are unavailable. Use search_files instead."
            )
        }
        let key = root.path
        if !force, let existing = indexes[key] {
            if (try? await needsRebuild(root: root, index: existing)) == false {
                return
            }
        }
        let cachedEntries = force ? [:] : loadCache(for: key)
        let candidates = candidateFiles(in: root)
        var chunks: [SemanticChunk] = []
        var files: [String: FileState] = [:]
        var diskEntries: [String: CachedFile] = [:]
        var reusedFiles = 0

        for url in candidates {
            try Task.checkCancellation()
            guard let attributes = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let modified = attributes.contentModificationDate,
                  let size = attributes.fileSize else { continue }
            let relative = String(url.path.dropFirst(root.path == "/" ? 1 : root.path.count + 1))

            if size > 300_000 {
                files[relative] = FileState(modified: modified, size: size, chunkCount: 0)
                continue
            }

            if !force,
               let cached = cachedEntries[relative],
               cached.size == size,
               cached.modified == modified {
                let pathTokens = Self.tokens(relative)
                let basenameTokens = Self.tokens(url.deletingPathExtension().lastPathComponent)
                let loaded = cached.chunks.map { chunk in
                    SemanticChunk(
                        path: relative,
                        startLine: chunk.startLine,
                        endLine: chunk.endLine,
                        text: chunk.text,
                        vector: chunk.vector,
                        tokens: Self.tokens(relative + "\n" + chunk.text),
                        pathTokens: pathTokens,
                        basenameTokens: basenameTokens,
                        declarations: Self.declarations(chunk.text)
                    )
                }
                chunks.append(contentsOf: loaded)
                files[relative] = FileState(
                    modified: cached.modified,
                    size: cached.size,
                    chunkCount: loaded.count
                )
                diskEntries[relative] = cached
                if !loaded.isEmpty { reusedFiles += 1 }
                continue
            }

            guard let data = try? Data(contentsOf: url) else { continue }
            let fileChunks: [SemanticChunk]
            if !data.contains(0), let text = String(data: data, encoding: .utf8), !text.isEmpty {
                fileChunks = chunk(text: text, path: relative, embedding: embedding)
            } else {
                fileChunks = []
            }
            chunks.append(contentsOf: fileChunks)
            files[relative] = FileState(
                modified: modified,
                size: size,
                chunkCount: fileChunks.count
            )
            diskEntries[relative] = CachedFile(
                modified: modified,
                size: size,
                chunks: fileChunks.map {
                    CachedChunk(
                        startLine: $0.startLine,
                        endLine: $0.endLine,
                        text: $0.text,
                        vector: $0.vector
                    )
                }
            )
        }

        var fileTokens: [String: Set<String>] = [:]
        for chunk in chunks { fileTokens[chunk.path, default: []].formUnion(chunk.tokens) }
        indexes[key] = WorkspaceIndex(
            chunks: chunks,
            files: files,
            builtAt: Date(),
            fileTokens: fileTokens,
            cachedFiles: reusedFiles
        )
        saveCache(diskEntries, for: key)
    }

    private var cacheDirectory: URL {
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
        guard !files.isEmpty else { return }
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

    private func needsRebuild(root: URL, index: WorkspaceIndex) async throws -> Bool {
        let candidates = candidateFiles(in: root)
        if candidates.count != index.files.count { return true }
        for url in candidates {
            let relative = String(url.path.dropFirst(root.path == "/" ? 1 : root.path.count + 1))
            guard let state = index.files[relative],
                  let attributes = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let modified = attributes.contentModificationDate,
                  let size = attributes.fileSize else { return true }
            if state.size != size || state.modified != modified {
                return true
            }
        }
        return false
    }

    private func candidateFiles(in root: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants]
        ) else { return [] }
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var seen = Set<String>()
        var files: [URL] = []
        for case let url as URL in enumerator {
            if skippedDirectories.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            guard supportedExtensions.contains(url.pathExtension.lowercased()),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let resolved = url.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(rootPrefix), seen.insert(resolved.path).inserted else { continue }
            files.append(resolved)
            if files.count >= 700 { break }
        }
        return files
    }

    private func chunk(text: String, path: String, embedding: NLEmbedding) -> [SemanticChunk] {
        let lines = text.components(separatedBy: "\n")
        let pathTokens = Self.tokens(path)
        let basenameTokens = Self.tokens(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
        let window = 40
        let overlap = 10
        var chunks: [SemanticChunk] = []
        var start = 0
        while start < lines.count, chunks.count < 90 {
            let end = min(start + window, lines.count)
            let slice = lines[start..<end]
            let body = slice.joined(separator: "\n")
            if body.count >= 80, body.count <= 4_000 {
                let meaningful = body.trimmingCharacters(in: .whitespacesAndNewlines)
                if meaningful.count >= 40,
                   meaningful.contains(where: { $0.isLetter }),
                   let vector = Self.embeddingVector(for: path + "\n" + String(body.prefix(1_500)), embedding: embedding) {
                    chunks.append(SemanticChunk(
                        path: path,
                        startLine: start + 1,
                        endLine: end,
                        text: meaningful,
                        vector: vector,
                        tokens: Self.tokens(path + "\n" + meaningful),
                        pathTokens: pathTokens,
                        basenameTokens: basenameTokens,
                        declarations: Self.declarations(meaningful)
                    ))
                }
            }
            if end >= lines.count { break }
            start += max(window - overlap, 1)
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
