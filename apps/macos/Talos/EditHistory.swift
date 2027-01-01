import CryptoKit
import Foundation
import Darwin

/// Only native file writes and text patches participate. A gap in coverage
/// invalidates the stack so a partial turn is never advertised as reversible.
struct EditHistory: Codable, Equatable, Sendable {
    private static let fileLimit = 256 * 1024
    private static let turnLimit = 1024 * 1024
    private static let pathLimit = 32

    struct Snapshot: Codable, Equatable, Sendable {
        let data: Data?
        let mode: Int?

        var fingerprint: Fingerprint {
            Fingerprint(digest: data.map { Data(SHA256.hash(data: $0)) }, size: data?.count ?? 0, mode: mode)
        }

        func restore(_ path: String, in root: URL, replacing expected: Snapshot, creating: Bool = false) throws {
            _ = try EditHistory.safeURL(path, in: root)
            let base = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard base >= 0 else { throw POSIXError(.EACCES) }
            defer { close(base) }
            let parent = (path as NSString).deletingLastPathComponent
            let filename = (path as NSString).lastPathComponent
            // Git may remove empty parent directories when deleting a file.
            // Walk from the pinned root without following replacement symlinks.
            var directory = dup(base)
            guard directory >= 0 else { throw POSIXError(.EIO) }
            defer { close(directory) }
            for part in parent.split(separator: "/").map(String.init) {
                let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                var next = openat(directory, part, flags)
                if next < 0, errno == ENOENT, expected.data == nil, data != nil {
                    guard mkdirat(directory, part, 0o755) == 0 else { throw POSIXError(.EACCES) }
                    next = openat(directory, part, flags)
                }
                guard next >= 0 else { throw POSIXError(.EACCES) }
                close(directory)
                directory = next
            }

            func checkCurrent() throws {
                guard try EditHistory.capture(paths: [path], in: root).files[path] == expected else {
                    throw ToolError.message("File changed while restoring \(path).")
                }
            }

            if let data, let mode, (0...0o777).contains(mode) {
                // Stage contents and permissions together. A failed write or
                // chmod must leave the original file intact for rollback.
                let temporary = ".talos-undo-" + UUID().uuidString
                // Let the process umask restrict new files. Only an existing
                // snapshot carries permissions that should be restored exactly.
                let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
                                creating ? mode_t(mode) : 0o600)
                guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer {
                    try? handle.close()
                    unlinkat(directory, temporary, 0)
                }
                try handle.write(contentsOf: data)
                guard creating || fchmod(fd, mode_t(mode)) == 0 else { throw POSIXError(.EACCES) }
                try checkCurrent()
                let flags = expected.data == nil ? UInt32(RENAME_EXCL) : 0
                guard renameatx_np(directory, temporary, directory, filename, flags) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } else if data == nil && mode == nil {
                try checkCurrent()
                guard unlinkat(directory, filename, 0) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } else {
                throw ToolError.message("Invalid edit snapshot.")
            }
        }
    }

    struct Fingerprint: Codable, Equatable, Sendable {
        let digest: Data?
        let size: Int
        let mode: Int?
    }

    struct Capture: Sendable {
        let workspace: String
        let files: [String: Snapshot]

        // Reuse the bounded undo read-back. If it disagrees, a successful
        // filesystem operation is insufficient evidence for a successful edit.
        func verifyWrite(in root: URL, written: Data) throws -> Changes? {
            guard written.count <= EditHistory.fileLimit else { return nil }
            guard let changes = finish(in: root, written: written) else {
                throw ToolError.message("The write ran, but the saved file could not be verified. Inspect it before making any further changes.")
            }
            return changes
        }

        func finish(in root: URL, written: Data? = nil) -> Changes? {
            guard let current = try? EditHistory.capture(paths: Array(files.keys), in: root),
                  current.workspace == workspace else { return nil }
            // Never treat an intervening user edit as the model's own output.
            if let written, current.files.count != 1 || current.files.values.first?.data != written { return nil }
            return Changes(workspace: workspace, before: files, after: current.files.mapValues(\.fingerprint))
        }
    }

    struct Changes: Codable, Equatable, Sendable {
        let workspace: String
        var before: [String: Snapshot]
        var after: [String: Fingerprint]
        var size: Int { before.values.reduce(0) { $0 + ($1.data?.count ?? 0) } }
    }

    private struct Turn: Codable, Equatable, Sendable {
        let id: UUID
        var changes: Changes
    }

    private var turns: [Turn] = []
    private var incomplete: UUID?

    var latestPaths: [String] {
        turns.last?.changes.before.keys.sorted() ?? []
    }

    static func prepare(file: URL, in root: URL) -> Capture? {
        let prefix = root.standardizedFileURL.path + "/"
        guard file.path.hasPrefix(prefix) else { return nil }
        return try? capture(paths: [String(file.path.dropFirst(prefix.count))], in: root)
    }

    /// Model-provided snippets and language server offsets apply to a precise
    /// version of one file. Use the same conflict check and atomic replacement
    /// as undo, preserving permissions and refusing links or new files.
    struct TextEdit {
        let root: URL
        let capture: Capture
        let path: String
        let original: Snapshot
        let bytes: Data

        init(file: URL, in root: URL) throws {
            guard let capture = EditHistory.prepare(file: file, in: root),
                  let (path, original) = capture.files.first,
                  let bytes = original.data, !bytes.contains(0),
                  String(data: bytes, encoding: .utf8) != nil else {
                throw ToolError.message("Use an existing regular UTF-8 file up to 256 KiB inside the workspace. For larger files use apply_patch.")
            }
            self.root = root
            self.capture = capture
            self.path = path
            self.original = original
            self.bytes = bytes
        }

        func commit(_ data: Data) throws {
            try Task.checkCancellation()
            guard data.count <= EditHistory.fileLimit, !data.contains(0) else {
                throw ToolError.message("The resulting text must be at most 256 KiB and contain no null bytes.")
            }
            guard WorkspacePath.canonical(root).path == capture.workspace else {
                throw ToolError.message("The workspace changed during the edit.")
            }
            try Snapshot(data: data, mode: original.mode).restore(path, in: root, replacing: original)
        }
    }

    static func prepare(patch: String, in root: URL) -> Capture? {
        guard patch.utf8.count <= fileLimit else { return nil }
        // Only ordinary unified diffs have one unambiguous path per file.
        // Renames, copies and special files still use the Git reverse command.
        let lines = patch.components(separatedBy: "\n")
        let unsupported = ["rename ", "copy ", "GIT binary patch", "Binary files ", "new file mode 120000"]
        guard !lines.contains(where: { line in unsupported.contains(where: { line.hasPrefix($0) }) }) else { return nil }
        let files = PatchPreview.parse(patch).files
        guard !files.isEmpty, files.allSatisfy({
            $0.hasCanonicalHeaders && !$0.hunks.isEmpty && !$0.isBinary
        }) else { return nil }
        return try? capture(paths: files.map(\.path), in: root)
    }

    private static func safeURL(_ path: String, in root: URL) throws -> URL {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let base = WorkspacePath.canonical(root)
        let file = base.appendingPathComponent(path)
        guard !path.contains("\0"), !parts.contains(where: {
            $0.isEmpty || $0 == "." || $0 == ".." || $0.lowercased() == ".git"
        }), WorkspacePath.canonical(file).path == base.path + "/" + path else {
            throw ToolError.message("Cannot undo a path outside the original workspace.")
        }
        return file
    }

    private static func capture(paths: [String], in root: URL) throws -> Capture {
        guard paths.count <= pathLimit, Set(paths.map { $0.lowercased() }).count == paths.count else {
            throw ToolError.message("Too many files or ambiguous paths in this edit.")
        }
        var files = [String: Snapshot]()
        var remaining = turnLimit
        for path in paths {
            let file = try safeURL(path, in: root)
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
                files[path] = Snapshot(data: nil, mode: nil)
                continue
            }
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.referenceCount] as? NSNumber)?.intValue == 1,
                  let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue, mode <= 0o777,
                  let size = (attributes[.size] as? NSNumber)?.intValue, size <= min(fileLimit, remaining) else {
                throw ToolError.message("Undo requires small regular files. Review \(path).")
            }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: size + 1) ?? Data()
            guard data.count == size else { throw ToolError.message("File changed while reading \(path).") }
            remaining -= size
            files[path] = Snapshot(data: data, mode: mode)
        }
        return Capture(workspace: WorkspacePath.canonical(root).path, files: files)
    }

    mutating func record(_ result: ToolResult, turnID: UUID) {
        guard result.status == .succeeded, incomplete != turnID else { return }
        func invalidate() {
            turns.removeAll()
            incomplete = turnID
        }
        guard let changes = result.editChanges else { invalidate(); return }
        var merged = changes
        if let previous = turns.last, previous.id == turnID {
            guard previous.changes.workspace == changes.workspace else { invalidate(); return }
            merged = previous.changes
            for (path, snapshot) in changes.before {
                if let expected = merged.after[path], expected != snapshot.fingerprint {
                    invalidate()
                    return
                }
                if merged.before[path] == nil { merged.before[path] = snapshot }
                merged.after[path] = changes.after[path]
            }
            turns.removeLast()
        }
        guard merged.before.count <= Self.pathLimit, merged.size <= Self.turnLimit,
              merged.after.values.reduce(0, { $0 + $1.size }) <= Self.turnLimit,
              Set(merged.before.keys.map { $0.lowercased() }).count == merged.before.count else {
            invalidate()
            return
        }
        // Rewriting identical bytes, or reverting an edit within the same
        // turn, should not consume an undo step or block earlier restores.
        for (path, snapshot) in merged.before where snapshot.fingerprint == merged.after[path] {
            merged.before.removeValue(forKey: path)
            merged.after.removeValue(forKey: path)
        }
        guard !merged.before.isEmpty else { return }
        turns.append(Turn(id: turnID, changes: merged))
        while turns.count > 10 || turns.reduce(0, { $0 + $1.changes.size }) > 4 * Self.turnLimit {
            turns.removeFirst()
        }
    }

    /// Walk backwards, retaining the latest expected state and the earliest
    /// original state of each path. Intermediate snapshots must chain exactly.
    private func combinedChanges(_ count: Int) throws -> Changes {
        guard let newest = turns.last else {
            throw ToolError.message("No edit turns are available to restore.")
        }
        guard count > 0, count <= turns.count else {
            throw ToolError.message("Choose between 1 and \(turns.count) available edit turns.")
        }
        var combined = Changes(workspace: newest.changes.workspace, before: [:], after: [:])
        for turn in turns.suffix(count).reversed() {
            let change = turn.changes
            guard change.workspace == combined.workspace, !change.before.isEmpty,
                  change.after.values.allSatisfy({ (0...Self.fileLimit).contains($0.size) }),
                  Set(change.before.keys) == Set(change.after.keys) else {
                throw ToolError.message("Missing snapshots or different workspaces. Restore fewer turns.")
            }
            for (path, previous) in change.before {
                if let next = combined.before[path] {
                    guard change.after[path] == next.fingerprint else {
                        throw ToolError.message("File changed between edit turns: \(path). Restore fewer turns.")
                    }
                } else {
                    combined.after[path] = change.after[path]
                }
                combined.before[path] = previous
            }
        }
        guard combined.before.count <= Self.pathLimit, combined.size <= Self.turnLimit,
              combined.after.values.reduce(0, { $0 + $1.size }) <= Self.turnLimit,
              Set(combined.before.keys.map { $0.lowercased() }).count == combined.before.count else {
            throw ToolError.message("This restore exceeds the edit limits or has ambiguous paths. Restore fewer turns.")
        }
        return combined
    }

    func previewUndo(turns count: Int) throws -> [String] {
        try combinedChanges(count).before.keys.sorted()
    }

    mutating func undo(in root: URL, turns count: Int = 1) throws {
        let changes = try combinedChanges(count)
        guard changes.workspace == WorkspacePath.canonical(root).path else {
            throw ToolError.message("No turn can be restored in this workspace.")
        }
        // Check every path before touching any file. Keep the current bytes
        // temporarily for rollback if the filesystem fails partway through.
        let paths = changes.before.keys.sorted()
        let current = try Self.capture(paths: paths, in: root)
        guard current.files.mapValues(\.fingerprint) == changes.after else {
            throw ToolError.message("Files changed since this turn. No files were restored.")
        }
        var restored = [String]()
        do {
            for path in paths {
                guard let prior = changes.before[path], let expected = current.files[path], prior != expected else { continue }
                try prior.restore(path, in: root, replacing: expected)
                restored.append(path)
            }
        } catch {
            var conflicts = [String]()
            for path in restored.reversed() {
                guard let prior = changes.before[path], let original = current.files[path] else { continue }
                do { try original.restore(path, in: root, replacing: prior) }
                catch { conflicts.append(path) }
            }
            if !conflicts.isEmpty {
                throw ToolError.message("Rollback was incomplete. Review " + conflicts.joined(separator: ", "))
            }
            throw error
        }
        turns.removeLast(count)
    }
}
