import Foundation
import AppKit

enum NativeMessage {
    static func read() -> [String: Any]? {
        guard let header = readExactly(4) else { return nil }
        let length = header.withUnsafeBytes { $0.load(as: UInt32.self) }.littleEndian
        guard length > 0, length <= 5_000_000 else { return nil }
        guard let body = readExactly(Int(length)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? nil
    }

    static func write(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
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
        var context: [String: Any] = [
            "url": params["url"] as? String ?? "",
            "title": params["title"] as? String ?? "",
            "text": String((params["text"] as? String ?? "").prefix(40_000)),
            "selection": String((params["selection"] as? String ?? "").prefix(8_000)),
            "savedAt": ISO8601DateFormatter().string(from: Date()),
        ]
        let folder = config.appSupport.appendingPathComponent("browser", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("page-context.json")
        guard let data = try? JSONSerialization.data(withJSONObject: context, options: [.prettyPrinted, .sortedKeys]),
              (try? data.write(to: file, options: .atomic)) != nil else {
            return ["ok": false, "error": "Could not save page context."]
        }
        context["ok"] = true
        context["path"] = file.path
        return context
    }

    static func loadPage(config: BridgeConfig) -> [String: Any] {
        let file = config.appSupport.appendingPathComponent("browser/page-context.json")
        guard let data = try? Data(contentsOf: file),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["ok": false, "error": "No page context has been saved yet."]
        }
        object["ok"] = true
        return object
    }

    static func openApp() -> [String: Any] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-b", "app.talos.macos"]
        do {
            try process.run()
            return ["ok": true, "opened": true]
        } catch {
            return ["ok": false, "error": error.localizedDescription]
        }
    }
}
