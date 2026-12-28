import Foundation

struct ComposerDraft {
    var text = ""
    var attachments: [URL] = []

    // Commands that just open UI or change modes must leave attached files in the draft.
    static func acceptsAttachments(command: String, body: String) -> Bool {
        !body.isEmpty && ["/goal", "/goal-run", "/plan", "/agent", "/chat", "/queue", "/skill"].contains(command)
    }

    func shouldClear(accepted: Bool, currentText: String, currentAttachments: [URL]) -> Bool {
        accepted && text == currentText && attachments == currentAttachments
    }
}

struct DictationText {
    private let base: String
    private var expected: String

    init(draft: String) {
        base = draft
        expected = draft
    }

    /// Speech recognition revises the whole transcript with each partial result.
    /// Any intervening keyboard edit or insertion belongs to the user.
    mutating func update(transcript: String, currentDraft: String) -> String? {
        guard currentDraft == expected else { return nil }
        let words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let separator = base.isEmpty || base.last?.isWhitespace == true || words.isEmpty ? "" : " "
        expected = base + separator + words
        return expected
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
    static func inlineMarkdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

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

struct TranscriptMatch: Equatable {
    let messageID: UUID
    let blockID: Int
    let text: String
    let range: Range<String.Index>

    // A streaming response can change between the search and the next render.
    func highlightRange(in value: AttributedString) -> Range<AttributedString.Index>? {
        guard text.utf8.elementsEqual(String(value.characters).utf8),
              let start = AttributedString.Index(range.lowerBound, within: value),
              let end = AttributedString.Index(range.upperBound, within: value) else { return nil }
        return start..<end
    }
}

struct TranscriptFindResults {
    private var matches: [TranscriptMatch] = []
    private(set) var index = 0
    private(set) var truncated = false
    var count: Int { matches.count }
    var current: TranscriptMatch? { matches.isEmpty ? nil : matches[index] }

    mutating func move(by step: Int) {
        guard !matches.isEmpty else { return }
        index = (index + step % count + count) % count
    }

    // Search what the user sees. This omits hidden instructions, Markdown
    // destinations and attachment payloads, while including code and tool output.
    static func search(_ query: String, in messages: [ChatMessage]) -> Self {
        var results = Self()
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return results }
        for message in messages where message.role != .system && !message.text.isEmpty {
            guard !Task.isCancelled else { return Self() }
            let markdown = message.role == .assistant
            let blocks = markdown ? TranscriptParser.blocks(message.text)
                : [TranscriptBlock(id: 0, kind: .prose, text: message.text)]
            for block in blocks {
                guard !Task.isCancelled else { return Self() }
                let text = markdown && block.kind == .prose
                    ? String(TranscriptParser.inlineMarkdown(block.text).characters) : block.text
                var start = text.startIndex
                while start < text.endIndex,
                      let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                             range: start..<text.endIndex), range.upperBound > start {
                    guard !Task.isCancelled else { return Self() }
                    // A one-letter search over a long tool log can produce millions of hits.
                    guard results.count < 10_000 else {
                        results.truncated = true
                        return results
                    }
                    results.matches.append(TranscriptMatch(messageID: message.id, blockID: block.id,
                                                           text: text, range: range))
                    start = range.upperBound
                }
            }
        }
        return results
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

extension ChatMessage {
    var textWithoutHookContext: String {
        guard role == .user, let suffix = text.range(of: "\n\nHook context:\n") else { return text }
        return String(text[..<suffix.lowerBound])
    }
}

/// Browse the current transcript by message identity. Only text enters the composer.
struct ComposerPromptHistory {
    enum Direction { case previous, next }
    private var cursor: UUID?
    private var original = ""
    private var recalled = ""
    private var edits: [UUID: String] = [:]

    func unsentDraft(replacing draft: String) -> String? {
        guard cursor != nil, !original.isEmpty, draft == recalled else { return nil }
        return original
    }

    mutating func move(_ direction: Direction, draft: String, messages: [ChatMessage]) -> String? {
        func isPrompt(_ message: ChatMessage) -> Bool {
            message.role == .user && !message.textWithoutHookContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let index = cursor.flatMap { id in messages.lastIndex { $0.id == id } }
        let target: ChatMessage?
        switch direction {
        case .previous:
            target = messages[..<(index ?? messages.endIndex)].last(where: isPrompt)
            guard target != nil else { return nil }
        case .next:
            guard cursor != nil else { return nil }
            target = index.flatMap { messages[($0 + 1)...].first(where: isPrompt) }
        }
        guard let target else {
            defer { self = Self() }
            return original
        }
        if let cursor {
            if draft != recalled { edits[cursor] = draft }
        } else {
            original = draft
        }
        cursor = target.id
        recalled = edits[target.id] ?? target.textWithoutHookContext
        return recalled
    }
}

struct SidebarNavigation: Equatable {
    struct Chat: Identifiable, Equatable {
        let id: UUID
        let title: String

        init(_ session: Session) {
            id = session.id
            title = session.title
        }
    }

    let visible: [Chat]
    let recent: [Chat]

    func adjacent(to selection: UUID?, forward: Bool) -> UUID? {
        guard let index = visible.firstIndex(where: { $0.id == selection }) else {
            return forward ? visible.first?.id : visible.last?.id
        }
        let next = index + (forward ? 1 : -1)
        return visible[(next + visible.count) % visible.count].id
    }
}

/// The sidebar and its keyboard shortcuts share filtering, ordering and row limits.
struct SidebarChats {
    static let previewLimit = 5
    let pinned: [Session]
    let grouped: [String: [Session]]
    let other: [Session]
    let archived: [Session]
    let navigation: SidebarNavigation

    init(sessions: [Session], projects: [Project], search: String, showArchived: Bool,
         expanded: Set<String>, showingAll: Set<String>) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchingPaths = Set(projects.lazy.filter {
            !query.isEmpty && $0.name.localizedCaseInsensitiveContains(query)
        }.map(\.path))
        let chats = sessions.filter { session in
            !session.archived && (query.isEmpty || session.title.localizedCaseInsensitiveContains(query)
                || session.preview.localizedCaseInsensitiveContains(query) || matchingPaths.contains(session.projectPath))
        }.sorted { $0.updatedAt > $1.updatedAt }
        let projectPaths = Set(projects.map(\.path))
        pinned = chats.filter(\.isPinned)
        grouped = Dictionary(grouping: chats.filter { !$0.isPinned }, by: \.projectPath)
        other = chats.filter { !$0.isPinned && !projectPaths.contains($0.projectPath) }
        archived = showArchived ? sessions.filter {
            $0.archived && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query))
        }.sorted { $0.updatedAt > $1.updatedAt } : []

        var visible = pinned.map(SidebarNavigation.Chat.init)
        for project in projects where !search.isEmpty || expanded.contains(project.path) {
            guard let rows = grouped[project.path] else { continue }
            let count = !search.isEmpty || showingAll.contains(project.path) ? rows.count : Self.previewLimit
            visible.append(contentsOf: rows.prefix(count).lazy.map(SidebarNavigation.Chat.init))
        }
        visible.append(contentsOf: other.lazy.map(SidebarNavigation.Chat.init))
        visible.append(contentsOf: archived.lazy.map(SidebarNavigation.Chat.init))
        navigation = SidebarNavigation(visible: visible, recent: chats.prefix(6).map(SidebarNavigation.Chat.init))
    }
}
