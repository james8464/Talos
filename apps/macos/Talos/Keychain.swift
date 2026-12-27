import Foundation
import Security
import LocalAuthentication

/// Persists provider credentials as macOS generic-password items.
enum Keychain {
    private static let service = "app.talos.macos"
    // Security calls may wait for Keychain authorization. Keep that blocking
    // work off both the main actor and Swift's cooperative executor.
    private static let queue = DispatchQueue(label: "app.talos.keychain", qos: .userInitiated)

    static func readAsync(account: String) async throws -> String? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, Error>) in
            queue.async {
                do { continuation.resume(returning: try lookup(account: account, interactive: true)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func saveAsync(_ value: String, account: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try save(value, account: account, interactive: true)
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func deleteAsync(account: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                let status = SecItemDelete(item(account: account) as CFDictionary)
                if status == errSecSuccess || status == errSecItemNotFound {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
                }
            }
        }
    }

    private static func item(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func query(account: String, interactive: Bool = false) throws -> [String: Any] {
        var query = item(account: account)
        guard !interactive else { return query }
        let context = LAContext()
        context.interactionNotAllowed = true
        // Authentication services can be unavailable in restricted processes.
        // Never submit a background request with an interactive context.
        guard context.interactionNotAllowed else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed))
        }
        query[kSecUseAuthenticationContext as String] = context
        return query
    }

    static func save(_ value: String, account: String, interactive: Bool = false) throws {
        let query = try query(account: account, interactive: interactive)
        let valueData = [kSecValueData as String: Data(value.utf8)]
        // Update in place so a failed replacement never deletes the old key
        // or resets its existing Keychain access controls.
        var status = SecItemUpdate(query as CFDictionary, valueData as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(valueData) { _, new in new } as CFDictionary, nil)
        }
        if status != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    static func read(account: String) -> String? {
        try? lookup(account: account)
    }

    private static func lookup(account: String, interactive: Bool = false) throws -> String? {
        var query = try query(account: account, interactive: interactive)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status == errSecSuccess ? errSecDecode : status))
        }
        return value
    }

    static func delete(account: String) {
        guard let request = try? query(account: account) else { return }
        SecItemDelete(request as CFDictionary)
    }
}
