import CryptoKit
import TalosToolParser
import XCTest

@MainActor
final class MCPPluginHookTests: XCTestCase {
    private func defaults() throws -> UserDefaults {
        let suite = "talos-validation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testManagedHooksAreTemporaryAndLocalUpdatesPersist() async throws {
        let preferences = try defaults()
        let store = HookStore(defaults: preferences)
        var local = HookDefinition(name: "Local", event: .preToolUse, command: "true", matcher: " Read, , WRITE ")
        XCTAssertTrue(local.summary.contains("Read"))
        XCTAssertTrue(HookEvent.allCases.allSatisfy { !$0.title.isEmpty && !$0.detail.isEmpty && $0.id == $0.rawValue })
        XCTAssertEqual(Set(HookEvent.allCases.map(\.symbol)).count, HookEvent.allCases.count)
        store.add(local)
        XCTAssertEqual(store.matching(event: .preToolUse, toolName: "read"), [local])
        XCTAssertEqual(store.matching(event: .preToolUse, toolName: "write"), [local])
        XCTAssertTrue(store.matching(event: .preToolUse).isEmpty)
        XCTAssertTrue(store.matching(event: .preToolUse, toolName: "reader").isEmpty)
        XCTAssertTrue(store.matching(event: .postToolUse, toolName: "read").isEmpty)
        local.matcher = "  "
        local.name = "Revised"
        store.update(local)
        XCTAssertTrue(local.matches(toolName: nil))
        store.setEnabled(local, false)
        store.setTrusted(local, true)
        XCTAssertTrue(store.enabled.isEmpty)
        local.enabled = false
        local.trusted = true
        XCTAssertEqual(HookStore(defaults: preferences).hooks, [local])
        let managed = HookDefinition(name: "Managed", event: .sessionStart, command: "true", matcher: "any")
        store.applyManaged([managed])
        XCTAssertTrue(store.managedLocked)
        XCTAssertEqual(store.matching(event: .sessionStart), [managed])
        store.remove(managed)
        store.add(local)
        store.setEnabled(managed, false)
        store.setTrusted(managed, true)
        var changed = managed
        changed.name = "Ignored"
        store.update(changed)
        XCTAssertEqual(store.hooks, [managed])
        store.clearManaged()
        XCTAssertFalse(store.managedLocked)
        XCTAssertEqual(store.hooks, [local])
        store.remove(local)
        XCTAssertTrue(HookStore(defaults: preferences).hooks.isEmpty)
    }

    func testHookLogBoundedAndBlockReasonPrecedence() async throws {
        let store = HookStore(defaults: try defaults())
        let hook = HookDefinition(name: "Fixture", event: .preToolUse, command: "true")
        for index in 0...40 {
            store.record(hook, event: hook.event, status: "\(index)", output: String(repeating: "é", count: 501))
        }
        XCTAssertEqual(store.log.count, 40)
        XCTAssertEqual(store.log.first?.status, "40")
        XCTAssertEqual(store.log.last?.status, "1")
        XCTAssertEqual(store.log.first?.output, String(repeating: "é", count: 500) + "…")
        func reason(blocked: Bool = true, reason: String?, output: String) -> String? {
            HookOutcome(exitCode: 7, timedOut: false, output: output, blocked: blocked, reason: reason, context: nil).blockReason
        }
        XCTAssertNil(reason(blocked: false, reason: "not used", output: "diagnostic"))
        XCTAssertEqual(reason(reason: "explicit", output: "diagnostic"), "explicit")
        XCTAssertEqual(reason(reason: "", output: "  diagnostic\n"), "diagnostic")
        XCTAssertEqual(reason(reason: nil, output: "\n"), "Hook exited with 7.")
        var summary = HookSummary()
        XCTAssertFalse(summary.hasContext)
        summary.contexts = ["fixture"]
        XCTAssertTrue(summary.hasContext)
    }

    func testHookEnvironmentAndPayloadIncludeToolArgumentsAndTruncatedResult() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let session = UUID()
        let command = #"""
        /bin/cat > request.json
        [[ "$TALOS_TOOL_NAME" = "read_file" && "$TALOS_EVENT" = "post_tool_use" &&
           "$TALOS_HOOK" = "Capture" && -n "$TALOS_SESSION_ID" && -d "$TALOS_WORKSPACE" ]] || exit 4
        echo '{"additionalContext":"observed"}'
        """#
        let hook = HookDefinition(name: "Capture", event: .postToolUse, command: command)
        let result = await HookRunner.run(hook, event: hook.event, workspace: fixture.root, sessionID: session,
                                          tool: .init(name: "read_file", arguments: ["path": .string("example")]),
                                          toolResult: String(repeating: "é", count: 30_001))
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.context, "observed")
        let data = try Data(contentsOf: fixture.root.appendingPathComponent("request.json"))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["tool_arguments"] as? [String: String], ["path": "example"])
        XCTAssertEqual(payload["tool_name"] as? String, "read_file")
        XCTAssertEqual(payload["session_id"] as? String, session.uuidString)
        XCTAssertEqual((payload["tool_result"] as? String)?.count, 30_000)
    }

    func testCatalogMergesLocalEntriesAndValidatesSignedPayloads() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let session = MockHTTPProtocol.session()
        defer { session.invalidateAndCancel() }
        let local = PluginCatalog(id: "shared", name: "Local", plugins: [
            CatalogPlugin(id: "local", name: "Local", version: "1", source: "../sources")
        ])
        try fixture.write("catalogs/ignored.txt", "ignored")
        try JSONEncoder().encode([local]).write(to: fixture.root.appendingPathComponent("catalogs/catalog.json"))
        let store = PluginStore(baseDirectory: fixture.root, defaults: try defaults(), session: session)
        let source = try XCTUnwrap(store.catalogPlugin(id: "local")?.source)
        XCTAssertEqual(WorkspacePath.canonical(URL(fileURLWithPath: source)).path,
                       WorkspacePath.canonical(fixture.root.appendingPathComponent("sources")).path)
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let address = "http://127.0.0.1/feed"
        func publish(_ data: Data) throws {
            let signature = try key.signature(for: data)
            MockHTTPProtocol.registry.set { _ in
                try MockHTTPResponse(200, ["payload": data.base64EncodedString(), "signature": signature.base64EncodedString()])
            }
        }
        let remote = [PluginCatalog(id: "shared", name: "Override", plugins: []),
                      PluginCatalog(id: "remote", name: "Cloud", plugins: [])]
        try publish(JSONEncoder().encode(remote))
        await store.loadRemoteCatalog(urlString: address, publicKeyBase64: publicKey)
        XCTAssertEqual(store.catalogs.map(\.name), ["Cloud", "Local"])
        XCTAssertNil(store.remoteCatalogError)
        await store.loadRemoteCatalog(urlString: address, publicKeyBase64: "invalid")
        XCTAssertTrue(store.remoteCatalogError?.contains("public key") == true)
        XCTAssertEqual(store.catalogs.map(\.name), ["Local"])
        try publish(Data("{}".utf8))
        await store.loadRemoteCatalog(urlString: address, publicKeyBase64: publicKey)
        XCTAssertTrue(store.remoteCatalogError?.contains("payload") == true)
        for (response, message) in [(try MockHTTPResponse(503, [:]), "503"), (try MockHTTPResponse(200, [:]), "malformed"),
                                    (MockHTTPResponse(data: Data(count: 2_000_001)), "larger")] {
            MockHTTPProtocol.registry.set { _ in response }
            await store.loadRemoteCatalog(urlString: address, publicKeyBase64: publicKey)
            XCTAssertTrue(store.remoteCatalogError?.contains(message) == true)
        }
        await store.loadRemoteCatalog(urlString: "http://remote.invalid/feed", publicKeyBase64: publicKey)
        XCTAssertTrue(store.remoteCatalogError?.contains("HTTPS") == true)
    }

    func testRemoteArchiveVerificationReplacementAndDisabledState() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let session = MockHTTPProtocol.session()
        defer { session.invalidateAndCancel() }
        let preferences = try defaults()
        let store = PluginStore(baseDirectory: fixture.root, defaults: preferences, session: session)
        var plugin = CatalogPlugin(id: "fixture", name: "Fixture", version: "1.9", source: "http://remote.invalid/plugin.zip")
        func rejected(_ message: String) async {
            do { try await store.install(plugin, catalog: "Fixture"); XCTFail("Accepted invalid archive") }
            catch { XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription) }
            XCTAssertFalse(store.isInstalled(plugin))
        }
        func serve(_ data: Data, status: Int = 200) {
            plugin.sha256 = SHA256.hash(data: data).map { String(format: "%02X", $0) }.joined()
            MockHTTPProtocol.registry.set { _ in MockHTTPResponse(status, data: data) }
        }
        XCTAssertFalse(store.updateAvailable(plugin))
        await rejected("HTTPS")
        plugin.source = "https://fixture.invalid/plugin.zip"
        await rejected("SHA-256")
        serve(Data(), status: 503)
        await rejected("503")
        serve(Data("invalid".utf8))
        await rejected("zip archives")
        plugin.sha256 = String(repeating: "0", count: 64)
        await rejected("digest")
        try fixture.write("source/readme", "fixture")
        try fixture.run("/usr/bin/zip", ["-qr", "missing.zip", "source"])
        serve(try Data(contentsOf: fixture.root.appendingPathComponent("missing.zip")))
        await rejected("no plugin.json")
        try fixture.write("source/plugin.json", #"{"name":"First","mcpServers":[{},{"name":"local","command":"true","args":["a",1],"env":{"k":"v","skip":1}}]}"#)
        try fixture.run("/usr/bin/zip", ["-qr", "nested.zip", "source"])
        serve(try Data(contentsOf: fixture.root.appendingPathComponent("nested.zip")))
        try await store.install(plugin, catalog: "Fixture")
        XCTAssertTrue(store.isInstalled(plugin))
        XCTAssertEqual(store.enabledMCPServers.count, 1)
        XCTAssertEqual(store.enabledMCPServers.first?.args, ["a"])
        XCTAssertEqual(store.enabledMCPServers.first?.env, ["k": "v"])
        let original = try XCTUnwrap(store.plugins.first)
        store.setEnabled(original, false)
        XCTAssertTrue(store.enabledMCPServers.isEmpty)
        XCTAssertTrue(PluginStore(baseDirectory: fixture.root, defaults: preferences, session: session).enabled.isEmpty)
        plugin.version = "1.9.0"
        XCTAssertFalse(store.updateAvailable(plugin))
        plugin.version = "1.10"
        XCTAssertTrue(store.updateAvailable(plugin))
        try fixture.write("plugin.json", #"{"name":"Updated"}"#)
        try fixture.run("/usr/bin/zip", ["-q", "root.zip", "plugin.json"])
        serve(try Data(contentsOf: fixture.root.appendingPathComponent("root.zip")))
        try await store.update(plugin, catalog: "New")
        XCTAssertEqual(store.installedPlugin(id: "fixture")?.catalog, "New")
        XCTAssertEqual(store.installedPlugin(id: "fixture")?.version, "1.10")
        XCTAssertTrue(store.enabled.isEmpty)
        store.setEnabled(try XCTUnwrap(store.plugins.first), true)
        XCTAssertEqual(store.enabled.first?.name, "Updated")
        try store.uninstall(plugin)
        XCTAssertTrue(store.plugins.isEmpty)
        XCTAssertThrowsError(try store.uninstall(plugin))
    }

    func testDependencyCycleOnInstallAndUpdateKeepsOriginalRemovable() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("source/plugin.json", #"{"name":"Fixture"}"#)
        let source = fixture.root.appendingPathComponent("source").absoluteString
        var plugin = CatalogPlugin(id: "root", name: "Root", version: "1", source: source, dependencies: ["dep"])
        let dep = CatalogPlugin(id: "dep", name: "Dependency", version: "1", source: source, dependencies: ["root"])
        let file = fixture.root.appendingPathComponent("catalog.json")
        let catalog = PluginCatalog(id: "fixture", name: "Fixture", plugins: [plugin, dep])
        try JSONEncoder().encode(catalog).write(to: file)
        let store = PluginStore(baseDirectory: fixture.root, catalogFile: file, defaults: try defaults())
        do { try await store.install(plugin, catalog: "Fixture"); XCTFail("Cycle installed") }
        catch { XCTAssertTrue(error.localizedDescription.contains("cycle")) }
        plugin.dependencies = ["missing"]
        do { try await store.install(plugin, catalog: "Fixture"); XCTFail("Missing dependency ignored") }
        catch { XCTAssertTrue(error.localizedDescription.contains("missing")) }
        plugin.dependencies = nil
        try await store.install(plugin, catalog: "Fixture")
        try await store.install(dep, catalog: "Fixture")
        plugin.version = "2"
        plugin.dependencies = ["dep"]
        do { try await store.update(plugin, catalog: "Fixture"); XCTFail("Dependency cycle created by update") }
        catch { XCTAssertTrue(error.localizedDescription.contains("cycle")) }
        XCTAssertEqual(store.installedPlugin(id: plugin.id)?.version, "1")
        try store.uninstall(dep)
        try store.uninstall(plugin)
    }
}
