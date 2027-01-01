import Foundation

struct GitChangedFile: Identifiable, Hashable, Sendable {
    let path: String
    let status: String
    let staged: Bool
    var sourcePath: String?

    var id: String { "\(status)|\(staged)|\(path)" }
    var conflicted: Bool { ["DD", "AU", "UD", "UA", "DU", "AA", "UU"].contains(status) }
    var unstaged: Bool { !staged || status.count == 2 }
}

/// A partially staged file has one row for each of its two comparisons.
struct GitReviewFile: Identifiable, Hashable, Sendable {
    let file: GitChangedFile
    let staged: Bool

    var id: String { "\(staged)|\(path)" }
    var path: String { file.path }
    var code: String {
        guard file.status.count == 2, !file.conflicted, file.status != "??" else { return file.status }
        return String(staged ? file.status.prefix(1) : file.status.suffix(1))
    }
    var paths: [String] {
        // Restoring a staged rename to the index takes both sides. A copy
        // leaves the source intact, including any separately staged edits.
        if code == "R", let source = file.sourcePath { return [source, path] }
        return [path]
    }
}

struct GitReviewLine: Identifiable, Sendable {
    let id: Int
    let text: String
    let oldNumber: Int?
    let newNumber: Int?

    // Hunk positions refer to different files on either side. In particular,
    // a deletion must reference the original line, never its replacement.
    static func parse(_ diff: String) -> [Self] {
        var old = 0, new = 0
        func start(_ field: Substring, sign: Character) -> Int? {
            guard field.first == sign else { return nil }
            return Int32(field.dropFirst().prefix { $0 != "," }).map(Int.init)
        }
        let lines = diff.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        return lines.enumerated().map { id, text in
            var left: Int?, right: Int?
            if text.hasPrefix("@@ ") {
                let words = text.split(separator: " ", maxSplits: 3)
                if words.count == 4, let a = start(words[1], sign: "-"), let b = start(words[2], sign: "+") {
                    old = a
                    new = b
                } else {
                    old = 0
                    new = 0
                }
            } else if text.hasPrefix("diff ") {
                old = 0
                new = 0
            } else {
                if old > 0, text.first == "-" || text.first == " " { left = old; old += 1 }
                if new > 0, text.first == "+" || text.first == " " { right = new; new += 1 }
            }
            return Self(id: id, text: text, oldNumber: left, newNumber: right)
        }
    }

    func reference(for selection: GitReviewFile) -> String? {
        guard let number = newNumber ?? oldNumber else { return nil }
        let original = newNumber == nil
        let path = original ? selection.paths[0] : selection.path
        let version = selection.staged ? (original ? "HEAD" : "index") : (original ? "index" : "working tree")
        return "\(String(reflecting: path)):\(number) (\(version))"
    }
}

/// Only GitService can create a review. Controls send a header's line ID,
/// never arbitrary patch text or file names supplied by a model.
struct GitFileReview: Sendable {
    fileprivate let root: URL
    fileprivate let selection: GitReviewFile
    fileprivate let text: String
    let lines: [GitReviewLine]
    let hunkHeaders: Set<Int>

    fileprivate init(root: URL, selection: GitReviewFile, text: String) {
        self.root = root
        self.selection = selection
        self.text = text
        lines = text.isEmpty ? [] : GitReviewLine.parse(text)

        // Require a complete, single-file, regular text modification. Keep
        // rename, mode, binary, conflicted and truncated changes file-only.
        guard selection.code == "M", selection.file.sourcePath == nil,
              text.hasSuffix("\n"), !text.contains("\u{fffd}"), !text.contains("\0"),
              lines.count > 5, lines[0].text.hasPrefix("diff --git "),
              lines[1].text.hasPrefix("index "),
              lines[1].text.hasSuffix(" 100644") || lines[1].text.hasSuffix(" 100755"),
              lines[2].text.hasPrefix("--- "), lines[3].text.hasPrefix("+++ "),
              lines[4].text.hasPrefix("@@ "),
              lines.dropFirst(4).dropLast().allSatisfy({ line in
                  line.text.hasPrefix("@@ ") || line.text.first.map { " +-\\".contains($0) } == true
              }) else {
            hunkHeaders = []
            return
        }
        hunkHeaders = Set(lines.compactMap { $0.text.hasPrefix("@@ ") ? $0.id : nil })
    }

    fileprivate func patch(at header: Int) -> Data? {
        guard hunkHeaders.contains(header) else { return nil }
        // Use the original bytes, including CRLFs and missing-newline markers.
        var raw = text.components(separatedBy: "\n")
        let end = hunkHeaders.filter { $0 > header }.min() ?? raw.count - 1
        let fields = raw[header].split(separator: " ", maxSplits: 3)
        guard fields.count == 4, fields[1].first == "-", fields[2].first == "+" else { return nil }
        let old = fields[1].dropFirst().prefix(while: \.isNumber)
        let new = fields[2].dropFirst().prefix(while: \.isNumber)
        guard !old.isEmpty, !new.isEmpty else { return nil }
        // Earlier hunks may insert or delete lines. Rebase the destination
        // offset so repeated context applies at the selected source location.
        if old != "0", new != "0" {
            let target = selection.staged ? old : new
            raw[header].replaceSubrange(target.startIndex..<target.endIndex, with: selection.staged ? new : old)
        }
        let patch = (raw.prefix(4) + raw[header..<end]).joined(separator: "\n") + "\n"
        return Data(patch.utf8)
    }
}

struct GitDraftComment: Identifiable {
    let id = UUID()
    let sessionID: UUID
    let root: URL
    let reference: String

    func appending(_ comment: String, to draft: String) -> String {
        draft + (draft.isEmpty ? "" : "\n\n") + reference + "\n" + comment.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct GitStatus: Equatable, Sendable {
    var branch: String?
    var files: [GitChangedFile] = []
    var projectPrefix = ""
    var ahead = 0
    var behind = 0
    var isRepository = false

    var hasChanges: Bool { !files.isEmpty }
    var hasConflicts: Bool { files.contains(where: \.conflicted) }

    func repositoryPath(for selection: GitReviewFile?) -> String? {
        (selection?.path ?? files.first?.path).map { projectPrefix + $0 }
    }

    func reviewFiles(staged: Bool) -> [GitReviewFile] {
        files.compactMap { file in
            guard staged ? (file.staged && !file.conflicted) : file.unstaged else { return nil }
            return GitReviewFile(file: file, staged: staged)
        }
    }
}

struct GitWorktree: Sendable {
    let path: String
    let branch: String
}

struct GitWorktreeInfo: Identifiable, Hashable, Sendable {
    let path: String
    let branch: String?
    let head: String
    let isBare: Bool
    let isLocked: Bool
    let isCurrent: Bool

    var id: String { path }

    var name: String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    var branchLabel: String {
        branch ?? "detached"
    }

    var isMain: Bool { isCurrent }
}

enum GitReviewScope: Equatable, Sendable {
    case working, staged, base(String), commit(String)

    init(_ text: String) throws {
        let parts = text.split(whereSeparator: \.isWhitespace).map(String.init)
        switch parts {
        case [], ["--working"]: self = .working
        case ["--staged"]: self = .staged
        default:
            guard parts.count == 2, ["--base", "--commit"].contains(parts[0]),
                  parts[1].utf8.count <= 255, !parts[1].contains(".."),
                  parts[1].range(of: #"^[a-zA-Z0-9_][a-zA-Z0-9_./-]*$"#, options: .regularExpression) != nil else {
                throw GitError.message("Usage: /review [--working | --staged | --base branch | --commit revision]")
            }
            self = parts[0] == "--base" ? .base(parts[1]) : .commit(parts[1])
        }
    }

    var title: String {
        switch self {
        case .working: return "Tracked working tree changes"
        case .staged: return "Staged changes"
        case .base(let base): return "Committed changes since branching from \(base)"
        case .commit(let revision): return "Commit \(revision)"
        }
    }
}

enum GitService {
    /// Read a bounded diff scoped to the selected folder. Never run an
    /// external diff program or a repository-defined text conversion filter.
    static func reviewDiff(in root: URL, scope: GitReviewScope) async throws -> String {
        func git(_ args: [String]) async throws -> String {
            try Task.checkCancellation()
            let result = await ToolRunner.runProcessDirect("/usr/bin/git", ["--literal-pathspecs"] + args,
                                                           directory: root, timeout: 30)
            try Task.checkCancellation()
            guard result.code == 0, !result.timedOut else {
                throw GitError.message("Git could not read this comparison. Check the project and revision.")
            }
            return result.text
        }
        let flags = ["--no-color", "--no-ext-diff", "--no-textconv", "--relative"]
        let selection = ["--", "."]
        switch scope {
        case .working:
            // Also works on an unborn branch, where diff HEAD would fail.
            let staged = try await git(["diff", "--cached"] + flags + selection)
            let working = try await git(["diff"] + flags + selection)
            return [("Staged", staged), ("Unstaged", working)].compactMap { label, diff in
                diff.isEmpty ? nil : label + "\n" + diff
            }.joined(separator: "\n")
        case .staged:
            return try await git(["diff", "--cached"] + flags + selection)
        case .base(let ref), .commit(let ref):
            let hash = try await git(["rev-parse", "--verify", "--end-of-options", ref + "^{commit}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard hash.range(of: "^(?:[0-9a-f]{40}|[0-9a-f]{64})$", options: .regularExpression) != nil else {
                throw GitError.message("The Git comparison must identify a single commit.")
            }
            if case .base = scope {
                return try await git(["diff"] + flags + [hash + "...HEAD"] + selection)
            }
            return try await git(["show", "--format=", "--diff-merges=first-parent"] + flags + [hash] + selection)
        }
    }

    static func originRemote(in root: URL) async -> String? {
        let result = await run(["remote", "get-url", "origin"], in: root)
        return result.code == 0 ? result.text.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    static func headRevision(in root: URL) async -> String? {
        let result = await run(["rev-parse", "--verify", "HEAD^{commit}"], in: root)
        return result.code == 0 ? result.text.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    static func worktreeDestination(in root: URL, name: String, branchPrefix: String) async -> GitWorktree {
        let slug = name
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let safeName = slug.isEmpty ? "task" : slug
        let branch = branchPrefix + safeName
        let parent = root.deletingLastPathComponent()
        var path = parent.appendingPathComponent(root.lastPathComponent + "-" + safeName, isDirectory: true)
        var suffix = 1
        while FileManager.default.fileExists(atPath: path.path) {
            path = parent.appendingPathComponent(root.lastPathComponent + "-" + safeName + "-\(suffix)", isDirectory: true)
            suffix += 1
        }

        return GitWorktree(path: path.path, branch: branch)
    }

    static func createWorktree(
        in root: URL,
        name: String,
        branchPrefix: String,
        baseRevision: String? = nil
    ) async -> Result<GitWorktree, Error> {
        let status = await status(in: root)
        guard status.isRepository else {
            return .failure(GitError.message("The project folder is not a Git repository."))
        }
        let destination = await worktreeDestination(in: root, name: name, branchPrefix: branchPrefix)
        var arguments = ["worktree", "add", "-b", destination.branch, destination.path]
        if let baseRevision {
            guard baseRevision.range(of: "^(?:[0-9a-f]{40}|[0-9a-f]{64})$", options: .regularExpression) != nil else {
                return .failure(GitError.message("The worktree base must be a commit hash."))
            }
            arguments.append(baseRevision)
        }
        let result = await run(arguments, in: root)
        guard result.code == 0 else {
            return .failure(GitError.message(result.text.isEmpty ? "git worktree add failed." : result.text))
        }
        return .success(destination)
    }

    static func listWorktrees(in root: URL) async -> [GitWorktreeInfo] {
        let result = await run(["worktree", "list", "--porcelain", "-z"], in: root, machineReadable: true)
        guard result.code == 0 else { return [] }
        let current = root.resolvingSymlinksInPath().standardizedFileURL.path
        var items: [GitWorktreeInfo] = []
        var path: String?
        var head = ""
        var branch: String?
        var bare = false
        var locked = false

        func flush() {
            guard let path else { return }
            let normalized = URL(fileURLWithPath: path)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            items.append(GitWorktreeInfo(
                path: normalized,
                branch: branch,
                head: head,
                isBare: bare,
                isLocked: locked,
                isCurrent: normalized == current || current.utf8.starts(with: (normalized + "/").utf8)
            ))
        }

        for line in result.text.components(separatedBy: "\0") {
            if line.isEmpty {
                flush()
                path = nil
                head = ""
                branch = nil
                bare = false
                locked = false
                continue
            }
            if line.hasPrefix("worktree ") {
                path = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("HEAD ") {
                head = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                let ref = String(line.dropFirst("branch ".count))
                branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            } else if line == "bare" {
                bare = true
            } else if line == "locked" || line.hasPrefix("locked ") {
                locked = true
            }
        }
        flush()
        return items
    }

    static func currentBranch(in root: URL) async -> String? {
        let result = await run(["branch", "--show-current"], in: root)
        let value = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.code == 0 && !value.isEmpty ? value : nil
    }

    static func mergeWorktree(
        in root: URL,
        branch: String,
        message: String? = nil
    ) async -> Result<String, Error> {
        // A merge updates the whole repository, even when opened from a
        // subdirectory. Never abort a merge already in progress.
        let status = await run(["--no-optional-locks", "status", "--porcelain=v1", "-z", "--untracked-files=normal"],
                               in: root, machineReadable: true)
        guard status.code == 0 else {
            return .failure(GitError.message("The project folder is not a Git repository."))
        }
        let pending = await run(["rev-parse", "--verify", "--quiet", "MERGE_HEAD"], in: root, machineReadable: true)
        guard pending.code == 1 else {
            return .failure(GitError.message(String(localized: "Finish the current merge before starting another one.")))
        }
        let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(GitError.message("Choose a branch to merge."))
        }
        if let current = await currentBranch(in: root), current == trimmed {
            return .failure(GitError.message("\(trimmed) is already the current branch."))
        }
        guard status.text.isEmpty else {
            return .failure(GitError.message(
                String(localized: "Commit or stash all changes in the repository before merging.")
            ))
        }

        let title = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let arguments = ["merge", "--no-ff", "-m", (title?.isEmpty == false ? title! : "Merge branch '\(trimmed)'"), "--", trimmed]
        let result = await run(arguments, in: root)
        guard result.code == 0 else {
            if result.code == 1 { _ = await run(["merge", "--abort"], in: root) }
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(GitError.message(text.isEmpty ? "Merge failed." : text))
        }
        return .success(result.text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func removeWorktree(
        in root: URL,
        path: String,
        branch: String?,
        force: Bool = false,
        deleteBranch: Bool = false
    ) async -> Result<String, Error> {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        let worktrees = await listWorktrees(in: root)
        guard let item = worktrees.dropFirst().first(where: { $0.path == target.path }),
              !item.isCurrent, item.branch == branch else {
            return .failure(GitError.message("The worktree or branch changed, or this is the current or main checkout. Refresh before removing it."))
        }

        var arguments = ["worktree", "remove"]
        if force { arguments.append("--force") }
        arguments.append(target.path)
        let removal = await run(arguments, in: root)
        guard removal.code == 0 else {
            let text = removal.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(GitError.message(text.isEmpty ? "git worktree remove failed." : text))
        }
        var notes = ["Removed worktree \(target.lastPathComponent)."]
        if deleteBranch, let branch, !branch.isEmpty {
            let deletion = await run(["branch", force ? "-D" : "-d", "--", branch], in: root)
            if deletion.code == 0 {
                notes.append("Deleted branch \(branch).")
            } else {
                let reason = deletion.text.trimmingCharacters(in: .whitespacesAndNewlines)
                notes.append("Kept branch \(branch): \(reason.isEmpty ? "it is not fully merged." : reason)")
            }
        }
        return .success(notes.joined(separator: "\n"))
    }

    private static func projectPrefix(in root: URL) async -> String? {
        if FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path) { return "" }
        let prefix = await run(["rev-parse", "--show-prefix"], in: root, machineReadable: true)
        guard prefix.code == 0, prefix.text.hasSuffix("\n") else { return nil }
        return String(prefix.text.dropLast())
    }

    static func status(in root: URL) async -> GitStatus {
        // Porcelain paths are repository-relative even when the workspace
        // is a subdirectory. List individual untracked files, never folders.
        guard let prefix = await projectPrefix(in: root) else { return GitStatus() }
        let result = await run(["--no-optional-locks", "status", "--porcelain=v1", "-b", "-z",
                                "--untracked-files=all", "--", "."], in: root, machineReadable: true)
        guard result.code == 0 else { return GitStatus() }
        var status = GitStatus(projectPrefix: prefix, isRepository: true)
        func relative(_ field: Substring, skipping offset: Int = 0) -> String? {
            // The status and directory prefixes are byte offsets. A leading
            // combining mark can join the separator into a single Character.
            let path = field.utf8.dropFirst(offset)
            guard path.starts(with: prefix.utf8) else { return nil }
            let local = path.dropFirst(prefix.utf8.count)
            return local.isEmpty ? nil : String(decoding: local, as: UTF8.self)
        }
        // NUL-delimited paths preserve spaces, newlines and non-ASCII names.
        var fields = result.text.split(separator: "\0").enumerated().makeIterator()
        while let (index, line) = fields.next() {
            if index == 0, line.hasPrefix("## ") {
                let branchInfo = String(line.dropFirst(3))
                if let range = branchInfo.range(of: "...") {
                    status.branch = String(branchInfo[..<range.lowerBound])
                } else if let range = branchInfo.range(of: " [") {
                    status.branch = String(branchInfo[..<range.lowerBound])
                } else {
                    let unborn = "No commits yet on "
                    status.branch = branchInfo.hasPrefix(unborn) ? String(branchInfo.dropFirst(unborn.count)) : branchInfo
                }
                if let ahead = regexInt("ahead (\\d+)", in: branchInfo) { status.ahead = ahead }
                if let behind = regexInt("behind (\\d+)", in: branchInfo) { status.behind = behind }
                continue
            }
            guard line.utf8.count >= 3 else { continue }
            let code = String(decoding: line.utf8.prefix(2), as: UTF8.self)
            let source = code.contains("R") || code.contains("C") ? fields.next().flatMap { relative($0.element) } : nil
            guard let path = relative(line, skipping: 3) else { continue }
            let staged = code.first != " " && code.first != "?"
            status.files.append(GitChangedFile(path: path, status: code.trimmingCharacters(in: .whitespaces),
                                               staged: staged, sourcePath: source))
        }
        return status
    }

    static func diff(in root: URL, path: String? = nil) async -> String {
        let selection = path.map { ["--", $0] } ?? []
        let arguments = ["--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", "--relative"] + selection
        let argumentsStaged = ["--literal-pathspecs", "diff", "--cached", "--no-ext-diff", "--no-textconv", "--relative"] + selection
        async let staged = ToolRunner.runProcessDirect("/usr/bin/git", argumentsStaged, directory: root, timeout: 30)
        async let unstaged = ToolRunner.runProcessDirect("/usr/bin/git", arguments, directory: root, timeout: 30)
        let combined = await [staged.text, unstaged.text]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n")
        if combined.isEmpty {
            return "No diff for this file. It may be untracked."
        }
        return combined
    }

    static func reviewFileDiff(in root: URL, selection: GitReviewFile) async throws -> String {
        try Task.checkCancellation()
        let untracked = selection.file.status == "??"
        let options = ["--literal-pathspecs", "-c", "diff.suppressBlankEmpty=false", "diff",
                       "--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/",
                       "--unified=3", "--inter-hunk-context=0", "--full-index"]
        let args: [String]
        if untracked {
            let file = root.appendingPathComponent(selection.path)
            guard WorkspacePath.contains(file, in: root),
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw GitError.message(String(localized: "Only regular files can be previewed."))
            }
            // Even after "--", no-index treats a lone dash as standard input.
            args = options + ["--no-index", "--", "/dev/null", selection.path == "-" ? "./-" : selection.path]
        } else {
            args = options + (selection.staged ? ["--cached"] : []) + ["--relative", "--"] + selection.paths
        }
        let result = await ToolRunner.runProcessDirect("/usr/bin/git", args, directory: root, timeout: 30)
        try Task.checkCancellation()
        // --no-index returns 1 to indicate the files differ.
        guard !result.timedOut, result.code == 0 || (untracked && result.code == 1) else {
            throw GitError.message(String(localized: "Git could not read this diff. Refresh and try again."))
        }
        return result.text
    }

    static func fileReview(in root: URL, selection: GitReviewFile) async throws -> GitFileReview {
        let text = try await reviewFileDiff(in: root, selection: selection)
        return GitFileReview(root: root, selection: selection, text: text)
    }

    static func toggleHunk(in root: URL, review: GitFileReview, header: Int) async -> Result<Void, Error> {
        let stale = GitError.message(String(localized: "This change is no longer available. Refresh and try again."))
        guard review.root == root, review.hunkHeaders.contains(header) else { return .failure(stale) }
        let selection = review.selection
        let current = await status(in: root)
        guard current.reviewFiles(staged: selection.staged).contains(selection) else { return .failure(stale) }

        do {
            let fresh = try await fileReview(in: root, selection: selection)
            guard fresh.text.utf8.elementsEqual(review.text.utf8), let patch = fresh.patch(at: header) else {
                return .failure(stale)
            }
            // An unlinked, private file supplies the same byte stream to
            // both processes, without leaving a patch on disk or in argv.
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("talos-hunk-XXXXXX").path
            var name = Array(path.utf8CString)
            let fd = mkstemp(&name)
            guard fd >= 0 else { return .failure(stale) }
            let input = FileHandle(fileDescriptor: fd)
            defer { try? input.close() }
            guard unlink(name) == 0 else { return .failure(stale) }
            try input.write(contentsOf: patch)
            try input.seek(toOffset: 0)

            var command = ["-c", "apply.ignoreWhitespace=false", "apply", "--cached", "--whitespace=nowarn", "-p1"]
            if selection.staged { command.append("--reverse") }
            if !current.projectPrefix.isEmpty { command.append("--directory=" + current.projectPrefix) }
            let check = await run(command + ["--check", "--numstat", "-z", "-"],
                                  in: root, machineReadable: true, input: input)
            let stat = check.text.split(separator: "\t", maxSplits: 2)
            let expected = current.projectPrefix + selection.path + "\0"
            guard check.code == 0, stat.count == 3, stat[2].utf8.elementsEqual(expected.utf8) else {
                return .failure(stale)
            }
            try Task.checkCancellation()
            try input.seek(toOffset: 0)
            let applied = await run(command + ["-"], in: root, input: input)
            guard applied.code == 0 else {
                return .failure(GitError.message(applied.text.isEmpty ? String(localized: "Git could not update the index.") : applied.text))
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    static func toggleStage(in root: URL, selection: GitReviewFile,
                            review: GitFileReview? = nil) async -> Result<Void, Error> {
        // Recheck the path and status before acting. Even a literal pathspec
        // names an entire subtree if a file has been replaced by a folder.
        let current = await status(in: root)
        let stale = GitError.message(String(localized: "This change is no longer available. Refresh and try again."))
        guard !selection.file.conflicted, current.reviewFiles(staged: selection.staged).contains(selection),
              selection.paths.allSatisfy({ path in
                  let subtree = path + "/"
                  return !path.hasSuffix("/") && !current.files.contains { $0.path.utf8.starts(with: subtree.utf8) }
              }) else {
            return .failure(stale)
        }
        // The status code can stay the same across edits. Compare the
        // displayed diff (including Git's full object IDs) before staging.
        if let review {
            guard review.root == root, review.selection == selection,
                  let text = try? await reviewFileDiff(in: root, selection: selection),
                  text.utf8.elementsEqual(review.text.utf8) else { return .failure(stale) }
        }
        return await updateIndex(in: root, paths: selection.paths, stage: !selection.staged)
    }

    private static func matchesStatus(_ expected: GitStatus?, in root: URL) async -> Bool {
        guard let expected else { return true }
        guard expected.isRepository, !expected.hasConflicts else { return false }
        return await status(in: root) == expected
    }

    static func stageAll(in root: URL, expected: GitStatus? = nil) async -> Result<Void, Error> {
        await updateIndex(in: root, paths: ["."], stage: true, expected: expected)
    }

    static func unstageAll(in root: URL, expected: GitStatus? = nil) async -> Result<Void, Error> {
        await updateIndex(in: root, paths: ["."], stage: false, expected: expected)
    }

    private static func updateIndex(in root: URL, paths: [String], stage: Bool,
                                    expected: GitStatus? = nil) async -> Result<Void, Error> {
        guard await matchesStatus(expected, in: root) else {
            return .failure(GitError.message(String(localized: "This change is no longer available. Refresh and try again.")))
        }
        let command = stage ? ["add", "-A"] : ["reset", "--quiet"]
        let result = await run(["--literal-pathspecs"] + command + ["--"] + paths, in: root)
        if result.code == 0 { return .success(()) }
        return .failure(GitError.message(result.text.isEmpty ? String(localized: "Git could not update the index.") : result.text))
    }

    static func commit(in root: URL, message: String, expected: GitStatus? = nil) async -> Result<String, Error> {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(GitError.message("A commit message is required.")) }
        guard await matchesStatus(expected, in: root) else {
            return .failure(GitError.message(String(localized: "This change is no longer available. Refresh and try again.")))
        }
        // Git commits the entire index, including siblings hidden by a
        // workspace filter. Never silently include those files.
        guard let prefix = await projectPrefix(in: root) else {
            return .failure(GitError.message(String(localized: "No repository")))
        }
        if !prefix.isEmpty {
            let staged = await run(["diff", "--cached", "--no-relative", "--no-renames", "--name-only", "-z"],
                                   in: root, machineReadable: true)
            guard staged.code == 0, staged.text.split(separator: "\0").allSatisfy({ $0.utf8.starts(with: prefix.utf8) }) else {
                return .failure(GitError.message(String(localized: "Open the repository root to review staged changes outside this folder.")))
            }
        }
        let result = await run(["commit", "-m", trimmed], in: root)
        if result.code == 0 { return .success(result.text) }
        return .failure(GitError.message(result.text.isEmpty ? "git commit failed." : result.text))
    }

    private static func regexInt(_ pattern: String, in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(text[range])
    }

    private struct ProcessResult: Sendable {
        let code: Int32
        let text: String
    }

    private static func run(_ arguments: [String], in root: URL, machineReadable: Bool = false,
                            input: FileHandle = .nullDevice) async -> ProcessResult {
        // Do not start another command after cancellation. Let an in-flight
        // index update finish rather than interrupting it with a lock held.
        guard !Task.isCancelled else { return ProcessResult(code: -1, text: CancellationError().localizedDescription) }
        return await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = arguments
            process.currentDirectoryURL = root
            process.environment = ProcessInfo.processInfo.environment.merging(["PWD": root.path]) { _, new in new }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = machineReadable ? FileHandle.nullDevice : pipe
            process.standardInput = input
            do {
                try process.run()
            } catch {
                return ProcessResult(code: -1, text: error.localizedDescription)
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            if machineReadable {
                // Lossy decoding can turn a path into a different valid file name.
                guard let text = String(data: data, encoding: .utf8) else { return ProcessResult(code: -1, text: "") }
                return ProcessResult(code: process.terminationStatus, text: text)
            }
            return ProcessResult(
                code: process.terminationStatus,
                text: String(decoding: data, as: UTF8.self)
            )
        }.value
    }
}

enum GitError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        }
    }
}
