import XCTest
import TalosToolParser
import CryptoKit

final class PluginAndMCPTests: XCTestCase {
    func testCodexMCPImportPreservesArgumentsAndSkipsAuthenticatedOrDuplicateServers() throws {
        let data = Data(#"""
        [
          {"name":"docs","enabled":true,"transport":{"type":"streamable_http","url":"https://example.org/mcp","http_headers_helper":null}},
          {"name":"echo","enabled":true,"transport":{"type":"stdio","command":"/usr/bin/echo","args":["one argument","two"],"env":null,"env_vars":[]}},
          {"name":"docs","enabled":true,"transport":{"type":"streamable_http","url":"https://other.example/mcp"}},
          {"name":"existing","enabled":true,"transport":{"type":"stdio","command":"/usr/bin/true"}},
          {"name":"disabled","enabled":false,"transport":{"type":"stdio","command":"/usr/bin/true"}},
          {"name":"private","enabled":true,"transport":{"type":"streamable_http","url":"https://example.org/mcp","env_http_headers":{"Authorization":"SECRET_NAME"}}},
          {"name":"helper","enabled":true,"transport":{"type":"streamable_http","url":"https://example.org/mcp","http_headers_helper":{"command":"/usr/bin/true","args":["header"]}}},
          {"name":"query","enabled":true,"transport":{"type":"streamable_http","url":"https://example.org/mcp?token=fixture"}},
          {"name":"environment","enabled":true,"transport":{"type":"stdio","command":"/usr/bin/true","env":{"API_KEY":"fixture"}}}
        ]
        """#.utf8)
        let preview = try CodexMCPImport.preview(data, existingNames: ["existing"])
        XCTAssertEqual(preview.servers.map(\.name), ["docs", "echo"])
        XCTAssertTrue(preview.servers.allSatisfy { !$0.enabled })
        XCTAssertEqual(preview.servers.first?.url, "https://example.org/mcp")
        XCTAssertEqual(preview.servers.last?.args, ["one argument", "two"])
        XCTAssertEqual(preview.skipped, ["docs", "existing", "disabled", "private", "helper", "query", "environment"])
    }

    @MainActor
    func testLocalPluginInstallDependenciesSkillsAndRemoval() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let suite = "talos-validation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try fixture.write("sources/base/plugin.json", #"{"name":"Base","skills":["skills"],"mcpServers":[{"name":"echo","command":"/usr/bin/true"}]}"#)
        try fixture.write("sources/base/skills/check/SKILL.md", "---\nname: Fixture check\ndescription: Verify fixture code\n---\nRead the fixture only.")
        try fixture.write("sources/feature/plugin.json", #"{"name":"Feature","skills":[]}"#)
        let base = CatalogPlugin(id: "base", name: "Base", version: "1.0.0", source: fixture.root.appendingPathComponent("sources/base").path)
        let feature = CatalogPlugin(id: "feature", name: "Feature", version: "1.0.0", source: fixture.root.appendingPathComponent("sources/feature").path, dependencies: ["base"])
        let catalog = PluginCatalog(id: "fixture", name: "Fixture", plugins: [base, feature])
        let catalogFile = fixture.root.appendingPathComponent("catalog.json")
        try JSONEncoder().encode(catalog).write(to: catalogFile)
        let store = PluginStore(baseDirectory: fixture.root.appendingPathComponent("app"), catalogFile: catalogFile, defaults: defaults)
        try await store.install(feature, catalog: "Fixture")
        XCTAssertEqual(store.installedPlugins.count, 2)
        XCTAssertEqual(store.enabledMCPServers.first?.name, "Base/echo")
        let skills = SkillStore(directory: fixture.root.appendingPathComponent("empty-skills"), defaults: defaults)
        skills.reload(extraDirectories: store.enabledSkillDirectories)
        XCTAssertTrue(skills.enabled.contains { $0.name == "Fixture check" })
        XCTAssertThrowsError(try store.uninstall(id: "base"), "Dependencies must not be removed under an installed plugin")
        try store.uninstall(id: "feature")
        try store.uninstall(id: "base")
        XCTAssertTrue(store.installedPlugins.isEmpty)
    }

    @MainActor
    func testPluginRejectsEscapingIdentifiersAndSkillPaths() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let suite = "talos-validation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try fixture.write("source/plugin.json", #"{"name":"Fixture","skills":["../../outside"]}"#)
        let store = PluginStore(baseDirectory: fixture.root.appendingPathComponent("app"), defaults: defaults)
        let bad = CatalogPlugin(id: "../escape", name: "Bad", version: "1", source: fixture.root.appendingPathComponent("source").path)
        do { try await store.install(bad, catalog: "Fixture"); XCTFail("Escaping IDs must fail") } catch {}
        let valid = CatalogPlugin(id: "fixture", name: "Fixture", version: "1", source: fixture.root.appendingPathComponent("source").path)
        try await store.install(valid, catalog: "Fixture")
        XCTAssertTrue(store.enabledSkillDirectories.isEmpty)
    }

    @MainActor
    func testSignedCatalogAcceptsValidAndRejectsTampering() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let session = MockHTTPProtocol.session(); defer { session.invalidateAndCancel() }
        let key = Curve25519.Signing.PrivateKey()
        let payload = try JSONEncoder().encode(PluginCatalog(id: "signed", name: "Signed", plugins: []))
        let signature = try key.signature(for: payload)
        MockHTTPProtocol.registry.set { _ in
            try MockHTTPResponse(200, ["payload": payload.base64EncodedString(), "signature": signature.base64EncodedString()])
        }
        let store = PluginStore(baseDirectory: fixture.root, session: session)
        await store.loadRemoteCatalog(urlString: "https://fixture.invalid/catalog", publicKeyBase64: key.publicKey.rawRepresentation.base64EncodedString())
        XCTAssertNil(store.remoteCatalogError)
        XCTAssertTrue(store.catalogs.contains { $0.id == "signed" })
        MockHTTPProtocol.registry.set { _ in
            try MockHTTPResponse(200, ["payload": Data("tampered".utf8).base64EncodedString(), "signature": signature.base64EncodedString()])
        }
        await store.loadRemoteCatalog(urlString: "https://fixture.invalid/catalog", publicKeyBase64: key.publicKey.rawRepresentation.base64EncodedString())
        XCTAssertTrue(store.remoteCatalogError?.contains("signature") == true)
    }

    private func server(in fixture: TestWorkspace) throws -> MCPClient {
        let code = #"""
import sys,json
sys.stderr.write("startup diagnostic " * 20000)
sys.stderr.flush()
for line in sys.stdin:
    try: m=json.loads(line)
    except ValueError: continue
    if 'id' not in m: continue
    method=m.get('method'); p=m.get('params',{})
    if method=='initialize': r={'protocolVersion':'2024-11-05','capabilities':{'tools':{},'resources':{}},'serverInfo':{'name':'fixture','version':'1'}}
    elif method=='tools/list': r={'tools':[{'name':'echo','description':'Echo fixture text','inputSchema':{'type':'object'}}]}
    elif method=='resources/list': r={'resources':[{'uri':'fixture://note','name':'Note','mimeType':'text/plain'}]}
    elif method=='resources/templates/list': r={'resourceTemplates':[]}
    elif method=='resources/read': r={'contents':[{'uri':p['uri'],'text':'Fixture resource','mimeType':'text/plain'}]}
    elif method=='tools/call':
        if p['name']=='hang': continue
        r={'content':[{'type':'text','text':p.get('arguments',{}).get('text','fixture')}], 'isError':p['name']=='fail'}
    else: r={}
    print(json.dumps({'jsonrpc':'2.0','id':m['id'],'result':r}),flush=True)
"""#
        try fixture.write("server.py", code)
        return MCPClient(config: MCPServerConfig(name: "fixture", command: "/usr/bin/python3", args: [fixture.root.appendingPathComponent("server.py").path]))
    }

    func testRealMCPStdioToolsResourcesAndNoisyServer() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let client = try server(in: fixture)
        do {
            try await client.start()
            let tools = try await client.listTools()
            XCTAssertEqual(tools.first?.toolName, "mcp__fixture__echo")
            let text = try await client.callTool(name: "echo", arguments: ["text": "Hello fixture"])
            XCTAssertEqual(text, "Hello fixture")
            let resources = try await client.listResources()
            let resource = try await client.readResource(uri: try XCTUnwrap(resources.first?.uri))
            XCTAssertEqual(resource.text, "Fixture resource")
            do { _ = try await client.callTool(name: "fail", arguments: [:]); XCTFail("MCP isError must fail") } catch {}
            await client.stop()
        } catch { await client.stop(); throw error }
    }

    func testMCPRequestCancellationReturnsPromptlyAndConnectionSurvives() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let client = try server(in: fixture)
        try await client.start()
        let call = Task { try await client.callTool(name: "hang", arguments: [:]) }
        try await Task.sleep(nanoseconds: 100_000_000)
        let start = Date()
        call.cancel()
        do { _ = try await call.value; XCTFail("Cancelled request must throw") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        let tools = try await client.listTools()
        XCTAssertEqual(tools.count, 1)
        await client.stop()
    }
}

extension PluginAndMCPTests {
    @MainActor
    func testProjectSkillsRejectSymlinkRootsEntriesAndNonRegularOrOversizeFiles() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let store = SkillStore(directory: fixture.root.appendingPathComponent("personal"))
        let project = fixture.root.appendingPathComponent("project")
        let skills = project.appendingPathComponent(".talos/skills")
        try fixture.write("external/export/SKILL.md", "Private")
        let external = fixture.root.appendingPathComponent("external")
        let manager = FileManager.default
        try manager.createDirectory(at: skills.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: skills, withDestinationURL: external)
        XCTAssertTrue(store.discover(workspace: project, extraDirectories: []).isEmpty)
        try manager.removeItem(at: skills)
        try fixture.write("project/.talos/skills/valid/SKILL.md", "Valid")
        try fixture.write("project/.talos/skills/excess/SKILL.md", String(repeating: "x", count: 262_145))
        try manager.createDirectory(at: skills.appendingPathComponent("notfile/SKILL.md"), withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: skills.appendingPathComponent("alias"),
                                       withDestinationURL: external.appendingPathComponent("export"))
        let found = store.discover(workspace: project, extraDirectories: [])
        XCTAssertEqual(found.map(\.name), ["valid"])
        XCTAssertEqual(found.first?.read(), "Valid")
    }

    @MainActor
    func testReadSkillRechecksPathAfterDiscoveryAndSupportsExternalPluginRoots() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("project/.talos/skills/check/SKILL.md", "Project")
        try fixture.write("plugins/inspect/SKILL.md", "Plugin")
        try fixture.write("outside", "Private")
        let project = fixture.root.appendingPathComponent("project")
        let plugins = fixture.root.appendingPathComponent("plugins")
        let store = SkillStore(directory: fixture.root.appendingPathComponent("personal"))
        let found = store.discover(workspace: project, extraDirectories: [plugins])
        XCTAssertEqual(found.map(\.name), ["check", "inspect"])
        let context = ToolContext(workspace: project.path, sandbox: .readOnly, network: false,
                                  enabledShell: false, enabledFileEdits: false, enabledComputerUse: false,
                                  enabledWeb: false, enabledBrowser: false, enabledPlan: false,
                                  skills: found, mcpTools: [], readOnly: true)
        let runner = ToolRunner(context: context)
        let plugin = await runner.run(ToolCall(name: "read_skill", arguments: ["name": .string("inspect")]))
        XCTAssertEqual(plugin.output, "Plugin")
        let path = project.appendingPathComponent(".talos/skills/check/SKILL.md")
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: fixture.root.appendingPathComponent("outside"))
        let read = await runner.run(ToolCall(name: "read_skill", arguments: ["name": .string("check")]))
        XCTAssertEqual(read.status, .failed)
        XCTAssertFalse(read.output.contains("Private"))
    }
}
