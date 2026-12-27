import Foundation

/// Pure title rules shared by the immediate fallback and on-device generation.
enum ChatTitle {
    static func fallback(for prompt: String) -> String {
        var text = prompt.components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? prompt
        text = text.replacingOccurrences(of: #"^(?i)(please\s+|can you\s+|could you\s+|help me\s+)"#,
                                        with: "", options: .regularExpression)
        return clipped(text, words: 8, characters: 60)
    }

    static func generated(_ response: String) -> String? {
        let text = response.trimmingCharacters(in: .whitespacesAndNewlines)
        // Reject explanations, reasoning, and code instead of turning them into titles.
        guard !text.contains("<think"), !text.contains("```"),
              text.split(whereSeparator: \.isNewline).count == 1 else { return nil }
        let cleaned = text.replacingOccurrences(of: #"^(?i)(title|titre)\s*:\s*"#,
                                                with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’#* "))
        guard !cleaned.isEmpty, cleaned.count <= 100 else { return nil }
        let diagnostic = cleaned.lowercased().trimmingCharacters(in: .punctuationCharacters)
        guard !["invalid operation", "operation failed", "request failed", "internal server error",
                "opération non valide", "échec de la requête"].contains(diagnostic) else { return nil }
        return clipped(cleaned, words: 8, characters: 60)
    }

    static func isLoopback(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") &&
        ["localhost", "127.0.0.1", "::1", "[::1]"].contains(url.host?.lowercased() ?? "") &&
        url.user == nil && url.password == nil
    }

    private static func clipped(_ text: String, words: Int, characters: Int) -> String {
        let normalized = text.split(whereSeparator: \.isWhitespace).prefix(words).joined(separator: " ")
        guard normalized.count > characters else { return normalized }
        let prefix = String(normalized.prefix(characters))
        // Keep whole words in spaced scripts; keep grapheme boundaries in others.
        if let space = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: space) > characters / 2 {
            return String(prefix[..<space])
        }
        return prefix
    }
}
