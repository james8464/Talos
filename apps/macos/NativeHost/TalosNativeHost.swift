import Foundation

enum NativeMessage {
    // Leave room for the path and status in Chrome's 1 MiB host reply.
    static let maxContextBytes = 1_000_000

    static func read() -> [String: Any]? {
        guard let header = readExactly(4) else { return nil }
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        guard length > 0, length <= 5_000_000 else { return nil }
        guard let body = readExactly(Int(length)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? nil
    }

    static func write(_ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        if data.count > 1024 * 1024 {
            data = Data(#"{"ok":false,"error":"Native reply too large."}"#.utf8)
        }
        var length = UInt32(data.count).littleEndian
        let header = withUnsafeBytes(of: &length) { Data($0) }
        FileHandle.standardOutput.write(header)
        FileHandle.standardOutput.write(data)
    }

    private static var buffer = Data()

    private static func readExactly(_ count: Int) -> Data? {
        while buffer.count < count {
            let chunk = FileHandle.standardInput.availableData
            if chunk.isEmpty { return nil }
            buffer.append(chunk)
        }
        let result = Data(buffer.prefix(count))
        buffer.removeFirst(count)
        return result
    }
}

struct BridgeConfig {
    let appSupport: URL

    static func load() -> BridgeConfig {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = support.appendingPathComponent("Talos", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return BridgeConfig(appSupport: folder)
    }
}

@main
struct TalosNativeHost {
    static func main() {
        let config = BridgeConfig.load()
        while true {
            guard let message = NativeMessage.read() else { break }
            let response = handle(message, config: config)
            NativeMessage.write(response)
        }
    }

    static func handle(
        _ message: [String: Any],
        config: BridgeConfig
    ) -> [String: Any] {
        let action = (message["action"] as? String) ?? "ping"
        let params = message["params"] as? [String: Any] ?? [:]
        switch action {
        case "ping":
            return [
                "ok": true,
                "app": "Talos",
                "version": "1.0",
            ]
        case "page":
            return savePage(params, config: config)
        case "context":
            return loadPage(config: config)
        case "open":
            return openApp()
        default:
            return ["ok": false, "error": "Unknown action \(action)."]
        }
    }

    static func savePage(_ params: [String: Any], config: BridgeConfig) -> [String: Any] {
        guard let url = params["url"] as? String,
              !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ["ok": false, "error": "Missing page URL."]
        }
        var context: [String: Any] = [
            "url": url,
            "title": params["title"] as? String ?? "",
            "text": String((params["text"] as? String ?? "").prefix(40_000)),
            "selection": String((params["selection"] as? String ?? "").prefix(8_000)),
            "savedAt": ISO8601DateFormatter().string(from: Date()),
        ]
        let folder = config.appSupport.appendingPathComponent("browser", isDirectory: true)
        do {
            let manager = FileManager.default
            let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: permissions)
            guard try manager.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory else {
                throw CocoaError(.fileWriteNoPermission)
            }
            // Also restrict snapshots from earlier installations.
            try manager.setAttributes(permissions, ofItemAtPath: folder.path)
        } catch {
            return ["ok": false, "error": "Could not secure page context."]
        }
        let file = folder.appendingPathComponent("page-context.json")
        guard let data = try? JSONSerialization.data(withJSONObject: context, options: [.prettyPrinted, .sortedKeys]),
              data.count <= NativeMessage.maxContextBytes else {
            return ["ok": false, "error": "Page context too large."]
        }
        guard (try? data.write(to: file, options: .atomic)) != nil else {
            return ["ok": false, "error": "Could not save page context."]
        }
        context["ok"] = true
        context["path"] = file.path
        return context
    }

    static func loadPage(config: BridgeConfig) -> [String: Any] {
        let file = config.appSupport.appendingPathComponent("browser/page-context.json")
        guard let attributes = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let handle = try? FileHandle(forReadingFrom: file) else {
            return ["ok": false, "error": "No page context has been saved yet."]
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: NativeMessage.maxContextBytes + 1),
              data.count <= NativeMessage.maxContextBytes,
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["ok": false, "error": "Saved page context is invalid or too large."]
        }
        object["ok"] = true
        return object
    }

    static func openApp() -> [String: Any] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-b", "app.talos.macos"]
        // Only length-prefixed replies belong on the native messaging pipe.
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                return ["ok": false, "error": "macOS could not open Talos."]
            }
            return ["ok": true, "opened": true]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }
}
