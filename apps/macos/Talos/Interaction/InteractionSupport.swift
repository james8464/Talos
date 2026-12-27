import Foundation

struct ComposerDraft {
    var text = ""
    var attachments: [URL] = []

    func shouldClear(accepted: Bool, currentText: String, currentAttachments: [URL]) -> Bool {
        accepted && text == currentText && attachments == currentAttachments
    }
}

enum ResultSelection {
    static func move(_ selected: String?, by offset: Int, in ids: [String]) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let selected, let index = ids.firstIndex(of: selected) else { return ids.first }
        return ids[min(max(index + offset, 0), ids.count - 1)]
    }
}

struct TranscriptBlock: Identifiable, Equatable {
    enum Kind: Equatable {
        case prose
        case code(language: String)
    }
    // Source order stays stable as the final block grows during streaming.
    let id: Int
    let kind: Kind
    let text: String
}

enum TranscriptParser {
    static func blocks(_ text: String) -> [TranscriptBlock] {
        var result: [TranscriptBlock] = []
        var lines: [String] = []
        var fence: Character?
        var fenceLength = 0
        var language = ""
        func flush() {
            guard !lines.isEmpty else { return }
            let content = lines.joined(separator: "\n")
            if fence != nil || !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.append(TranscriptBlock(id: result.count,
                    kind: fence == nil ? .prose : .code(language: language), text: content))
            }
            lines = []
        }
        for line in text.components(separatedBy: "\n") {
            let indent = line.prefix(while: { $0 == " " }).count
            let trimmed = line.dropFirst(min(indent, 3))
            let marker = trimmed.first
            let count = trimmed.prefix(while: { $0 == marker }).count
            if indent <= 3, let marker, (marker == "`" || marker == "~"), count >= 3 {
                let suffix = trimmed.dropFirst(count)
                if fence == nil {
                    flush()
                    fence = marker
                    fenceLength = count
                    language = String(suffix.trimmingCharacters(in: .whitespaces).prefix(40))
                    continue
                } else if marker == fence, count >= fenceLength,
                          suffix.trimmingCharacters(in: .whitespaces).isEmpty {
                    flush()
                    fence = nil
                    language = ""
                    continue
                }
            }
            lines.append(line)
        }
        flush()
        return result
    }
}

/// A bounded cache for the active conversation’s local token count. Streaming
/// replaces the entry; it never accumulates previous conversation contents.
struct ContextTokenCache {
    private struct Input: Equatable {
        let model: String
        let texts: [String]
        let hasAttachments: Bool
    }
    private var input: Input?
    private var storedCount = 0

    mutating func count(
        model: String,
        texts: [String],
        hasAttachments: Bool,
        calculate: () -> Int
    ) -> Int {
        let next = Input(model: model, texts: texts, hasAttachments: hasAttachments)
        if input == next { return storedCount }
        let count = calculate()
        input = next
        storedCount = count
        return count
    }
}

enum SessionSearch {
    static func results(_ sessions: [Session], query: String, resuming: Bool) -> [Session] {
        let matches = sessions.filter { session in
            guard !session.archived else { return false }
            if query.isEmpty || session.title.localizedCaseInsensitiveContains(query) { return true }
            if !resuming { return session.preview.localizedCaseInsensitiveContains(query) }
            return session.projectPath.localizedCaseInsensitiveContains(query)
                || session.messages.reversed().contains {
                    ($0.role == .user || $0.role == .assistant) && $0.text.localizedCaseInsensitiveContains(query)
                }
        }
        if resuming { return matches.sorted { $0.updatedAt > $1.updatedAt } }
        return Array(matches.prefix(query.isEmpty ? 4 : 8))
    }
}
