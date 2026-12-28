import Foundation
import XCTest

struct TestWorkspace {
    let root: URL
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("talos-validation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
    @discardableResult
    func run(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = root
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "TalosFixtureProcess", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: text])
        }
        return text
    }
    func git(_ args: [String]) throws -> String { try run("/usr/bin/git", args) }
}

struct MockHTTPResponse {
    let status: Int
    let data: Data
    let headers: [String: String]
    init(_ status: Int = 200, _ object: Any) throws {
        self.init(status, data: try JSONSerialization.data(withJSONObject: object))
    }
    init(_ status: Int = 200, data: Data, headers: [String: String] = ["Content-Type": "application/json"]) {
        self.status = status
        self.data = data
        self.headers = headers
    }
}

/// Only test sessions use this protocol. Every mutable handler/request access
/// is protected by the lock; no real credentials or network requests enter it.
final class MockHTTPRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((URLRequest) throws -> MockHTTPResponse)?
    func set(_ value: @escaping (URLRequest) throws -> MockHTTPResponse) {
        lock.lock(); defer { lock.unlock() }; handler = value
    }
    func respond(_ request: URLRequest) throws -> MockHTTPResponse {
        lock.lock(); let value = handler; lock.unlock()
        guard let value else { throw URLError(.badServerResponse) }
        return try value(request)
    }
}

final class MockHTTPProtocol: URLProtocol {
    static let registry = MockHTTPRegistry()
    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let fixture = try Self.registry.respond(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: fixture.status, httpVersion: "HTTP/1.1",
                                           headerFields: fixture.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: fixture.data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockHTTPProtocol.self]
        return URLSession(configuration: config)
    }
    static func body(_ request: URLRequest) throws -> [String: Any] {
        if let data = request.httpBody { return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:] }
        guard let stream = request.httpBodyStream else { return [:] }
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(contentsOf: buffer.prefix(n))
        }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
}
