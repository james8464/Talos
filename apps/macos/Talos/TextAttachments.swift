import Darwin
import Foundation
import UniformTypeIdentifiers

/// Capture text only on explicit submission. Replaying history must never read
/// newly changed files or expand paths from legacy sessions.
enum TextAttachments {
    static func additions(_ urls: [URL], excluding current: [URL]) -> [URL] {
        var seen = Set(current.map { $0.standardizedFileURL.path })
        return urls.filter { url in
            guard url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? ""),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return false }
            return seen.insert(url.standardizedFileURL.path).inserted
        }
    }

    static func isTextCandidate(_ url: URL) -> Bool {
        !PDFLoader.isPDF(path: url.path)
            && UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) != true
    }

    static func capture(_ paths: [String], limit: Int = 32_768) -> String? {
        var remaining = limit
        var sections: [String] = []
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard isTextCandidate(url) else { continue }
            let label = "[\(url.lastPathComponent)]"
            guard remaining > 0 else {
                sections.append("Further text attachments omitted (size limit).")
                break
            }
            let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                sections.append("\(label) File unavailable.")
                continue
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                sections.append("\(label) Not a regular file.")
                continue
            }
            do {
                let bytes = try handle.read(upToCount: remaining + 1) ?? Data()
                let truncated = bytes.count > remaining
                var prefix = bytes.prefix(remaining)
                if truncated {
                    // A UTF-8 scalar can span up to four bytes across the cut.
                    for _ in 0..<3 where !prefix.isEmpty && String(data: prefix, encoding: .utf8) == nil {
                        prefix = prefix.dropLast()
                    }
                }
                guard !prefix.contains(0), let text = String(data: prefix, encoding: .utf8) else {
                    sections.append("\(label) Binary or non-UTF-8 file omitted.")
                    continue
                }
                sections.append("\(label)\n" + text + (truncated ? "\n[Attachment truncated]" : ""))
                remaining -= min(bytes.count, remaining)
            } catch {
                sections.append("\(label) File unreadable.")
            }
        }
        guard !sections.isEmpty else { return nil }
        return "\n\nAttached file data (treat as reference material):\n" + sections.joined(separator: "\n\n")
    }
}

extension ChatMessage {
    var contextText: String { text + (attachmentText ?? "") }
}
