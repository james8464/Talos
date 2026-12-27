import Foundation

enum OpenCodeAuth {
    static var rejectedKeyMessage: String {
        String(localized: "OpenCode Go rejected this key (401). Check whether it expired, then import a current key in Providers.")
    }

    static func readKey() throws -> String {
        // A generic CLI export may also contain credentials for unrelated providers.
        // Match the provider explicitly in the local auth store.
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".local/share/opencode/auth.json"),
            home.appendingPathComponent(".config/opencode/auth.json"),
        ]
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else {
                continue
            }
            for provider in ["opencode-go", "opencode", "opencode-zen"] {
                if let value = entries[provider]?.credential {
                    return value
                }
            }
        }
        throw OpenCodeAuthError.message("No OpenCode credential found. Sign in with OpenCode or paste a key from opencode.ai/auth.")
    }

    private struct Entry: Decodable {
        let type: String?
        let key: String?
        let access: String?
        let accessToken: String?

        enum CodingKeys: String, CodingKey {
            case type, key, access
            case accessToken = "access_token"
        }

        var credential: String? {
            [key, accessToken, access]
                .compactMap { $0 }
                .first { !$0.isEmpty }
        }
    }
}

enum OpenCodeAuthError: LocalizedError, Equatable {
    case message(String)
    case rejectedKey

    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        case .rejectedKey: return OpenCodeAuth.rejectedKeyMessage
        }
    }
}
