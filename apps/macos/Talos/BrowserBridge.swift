import CryptoKit
import Foundation

/// The host writes one snapshot. Loading it never contacts a model or the site.
struct SavedBrowserPage: Decodable, Equatable {
    let title: String
    let text: String
    let selection: String
    let url: String

    static func load(from support: URL) throws -> Self {
        let file = support.appendingPathComponent("Talos/browser/page-context.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw ToolError.message(String(localized: "Save a page or selection with the Talos browser extension first."))
        }
        let invalid = ToolError.message(String(localized: "The saved page is empty, invalid or too large. Save it again in Chrome."))
        let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { throw invalid }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: 1_000_001), bytes.count <= 1_000_000,
              let page = try? JSONDecoder().decode(Self.self, from: bytes),
              !page.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !page.excerpt(selectionOnly: false).isEmpty || !page.excerpt(selectionOnly: true).isEmpty else {
            throw invalid
        }
        return page
    }

    func excerpt(selectionOnly: Bool) -> String {
        (selectionOnly ? selection : text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // No URL credentials, query parameters, fragments, or local paths in a draft.
    var source: String {
        guard let address = URL(string: url), let scheme = address.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = address.host, !host.isEmpty else {
            return String(localized: "Saved browser text")
        }
        return host
    }

    func quotation(selectionOnly: Bool) -> String {
        let body = excerpt(selectionOnly: selectionOnly)
        guard !body.isEmpty else { return "" }
        let lines = body.components(separatedBy: .newlines).map { "> " + $0 }
        return source + "\n" + lines.joined(separator: "\n")
    }
}

enum BrowserBridge {
    static let assets = ["manifest.json", "background.js", "bridge.js", "popup.html", "popup.js"]
    private struct ExtensionManifest: Decodable { let key: Data }

    /// Register for the current user only. Work from a separate copy so Chrome
    /// never writes generated extension metadata into the signed app bundle.
    static func install(bundle: URL, support: URL) throws -> URL {
        let manager = FileManager.default
        let helper = bundle.appendingPathComponent("Contents/Helpers/TalosNativeHost")
        let resources = bundle.appendingPathComponent("Contents/Resources/talos-browser", isDirectory: true)
        guard manager.isExecutableFile(atPath: helper.path),
              assets.allSatisfy({ manager.isReadableFile(atPath: resources.appendingPathComponent($0).path) }) else {
            throw ToolError.message(String(localized: "The browser bridge is missing. Reinstall Talos and try again."))
        }
        let manifest = try JSONDecoder().decode(ExtensionManifest.self,
            from: Data(contentsOf: resources.appendingPathComponent("manifest.json")))
        guard !manifest.key.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        // Chromium maps the first 32 hexadecimal digits of the public key
        // digest to letters a...p. Only this extension can open the host.
        let letters = Array("abcdefghijklmnop")
        let id = String(SHA256.hash(data: manifest.key).prefix(16).flatMap { byte in
            [letters[Int(byte >> 4)], letters[Int(byte & 15)]]
        })
        let registration: [String: Any] = [
            "name": "app.talos.native", "description": "Talos browser bridge", "type": "stdio",
            "path": helper.path, "allowed_origins": ["chrome-extension://\(id)/"]
        ]
        let data = try JSONSerialization.data(withJSONObject: registration, options: [.sortedKeys, .prettyPrinted])
        let destination = support.appendingPathComponent("Talos/Chrome Extension", isDirectory: true)
        let hosts = support.appendingPathComponent("Google/Chrome/NativeMessagingHosts", isDirectory: true)
        try manager.createDirectory(at: hosts, withIntermediateDirectories: true)
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        for asset in assets {
            try Data(contentsOf: resources.appendingPathComponent(asset))
                .write(to: destination.appendingPathComponent(asset), options: .atomic)
        }
        try data.write(to: hosts.appendingPathComponent("app.talos.native.json"), options: .atomic)
        return destination
    }
}
