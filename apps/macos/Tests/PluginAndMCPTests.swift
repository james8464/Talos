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
        try fixture.write("sources/base/plugin.json", "{")
        var broken = base
        broken.version = "2.0.0"
        do { try await store.update(broken, catalog: "Fixture"); XCTFail("Malformed update must fail") } catch {}
        store.reload()
        XCTAssertEqual(store.installedPlugin(id: base.id)?.version, "1.0.0")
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
        XCTAssertFalse(store.catalogs.contains { $0.id == "signed" })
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

extension PluginAndMCPTests {
    func testDiscoveryPaginatesToolsResourcesAndTemplatesAndRejectsCursorLoops() async throws {
        let session = MockHTTPProtocol.session()
        defer { session.invalidateAndCancel() }
        let client = MCPHTTPClient(config: MCPServerConfig(name: "paged"),
                                   endpoint: URL(string: "https://fixture.invalid/mcp")!, session: session)
        MockHTTPProtocol.registry.set { request in
            let body = try MockHTTPProtocol.body(request)
            let method = body["method"] as? String ?? ""
            let key = ["tools/list": "tools", "resources/list": "resources",
                       "resources/templates/list": "resourceTemplates"][method] ?? "unexpected"
            let cursor = (body["params"] as? [String: Any])?["cursor"] as? String
            if let cursor { XCTAssertEqual(cursor, "opaque +/=") }
            let name = cursor == nil ? "first" : "second"
            var result: [String: Any] = [key: [["name": name, "uri": name, "uriTemplate": name]]]
            if cursor == nil { result["nextCursor"] = "opaque +/=" }
            return try MockHTTPResponse(200, ["jsonrpc": "2.0", "id": body["id"]!, "result": result])
        }
        let tools = try await client.listTools()
        let resources = try await client.listResources()
        let templates = try await client.listResourceTemplates()
        XCTAssertEqual(tools.map(\.name), ["first", "second"])
        XCTAssertEqual(resources.map(\.uri), ["first", "second"])
        XCTAssertEqual(templates.map(\.uriTemplate), ["first", "second"])
        MockHTTPProtocol.registry.set { request in
            let body = try MockHTTPProtocol.body(request)
            let result: [String: Any] = ["tools": [], "nextCursor": "repeat"]
            return try MockHTTPResponse(200, ["jsonrpc": "2.0", "id": body["id"]!, "result": result])
        }
        do { _ = try await client.listTools(); XCTFail("Repeated cursor must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("repeated")) }
    }

    func testHTTPNegotiatesVersionValidatesReplyAndReturnsStructuredContent() async throws {
        let session = MockHTTPProtocol.session()
        defer { session.invalidateAndCancel() }
        let client = MCPHTTPClient(config: MCPServerConfig(name: "fixture"),
                                   endpoint: URL(string: "https://fixture.invalid/mcp")!, session: session)
        MockHTTPProtocol.registry.set { request in
            let body = try MockHTTPProtocol.body(request)
            if body["method"] as? String == "initialize" {
                return try MockHTTPResponse(200, ["id": body["id"]!, "result": ["protocolVersion": "2025-06-18"]])
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-06-18")
            if body["method"] as? String == "notifications/initialized" { return try MockHTTPResponse(202, [:]) }
            let name = (body["params"] as? [String: Any])?["name"] as? String
            if name == "rejected" {
                return try MockHTTPResponse(200, ["id": body["id"]!, "error": ["message": "fixture rejected"]])
            }
            let result = ["structuredContent": ["answer": 42]]
            return try MockHTTPResponse(200, ["id": name == "wrong" ? -1 : body["id"]!, "result": result])
        }
        try await client.start()
        let result = try await client.callTool(name: "structured", arguments: [:])
        XCTAssertEqual(result, #"{"answer":42}"#)
        do { _ = try await client.callTool(name: "wrong", arguments: [:]); XCTFail("Wrong ID must fail") }
        catch { XCTAssertTrue(error.localizedDescription.contains("matching")) }
        do { _ = try await client.callTool(name: "rejected", arguments: [:]); XCTFail("RPC error must fail") }
        catch { XCTAssertEqual(error.localizedDescription, "fixture rejected") }
    }

    func testStdioServerRequestStringIDsAndResourceOwnership() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("stdio.py", #"""
import json, sys
for line in sys.stdin:
    request=json.loads(line)
    if 'id' not in request: continue
    method=request['method']
    if method=='initialize':
        print(json.dumps({'jsonrpc':'2.0','method':'ping','id':'server-request'}),flush=True)
        reply=json.loads(sys.stdin.readline())
        assert reply['id']=='server-request' and reply['result']=={}
        result={'protocolVersion':'2025-11-25','capabilities':{'resources':{}}}
    elif method=='resources/list': result={'resources':[{'uri':'fixture://shared'}]}
    elif method=='resources/read': result={'contents':[{'uri':'fixture://shared','text':sys.argv[1]}]}
    elif method=='tools/list': result={'tools':[{'name':'identity'}]}
    elif method=='tools/call': result={'content':[{'type':'text','text':sys.argv[1]}]}
    else: result={'resourceTemplates':[]}
    print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':result}),flush=True)
"""#)
        let configs = ["one", "two"].map { MCPServerConfig(name: $0, command: "/usr/bin/python3",
                                                            args: [fixture.root.appendingPathComponent("stdio.py").path, $0]) }
        let manager = MCPManager()
        let revision = UUID()
        let discovery = await manager.connect(configs, revision: revision)
        XCTAssertTrue(discovery.errors.isEmpty, discovery.errors.joined(separator: ", "))
        XCTAssertEqual(discovery.resources.count, 2)
        let ambiguous = await manager.readResource(uri: "fixture://shared")
        XCTAssertThrowsError(try ambiguous.get())
        let chosen = await manager.readResource(uri: "fixture://shared", serverID: configs[1].id)
        XCTAssertEqual(try chosen.get().text, "two")

        let name = "mcp__one__identity"
        let target = try XCTUnwrap(MCPCallTarget(name, in: discovery.tools, revision: revision))
        XCTAssertNil(MCPCallTarget(name, in: discovery.tools + [target.tool], revision: revision))
        let initial = await manager.call(target, arguments: [:])
        XCTAssertEqual(try initial.get(), "one")
        // A server can change its command while keeping its UUID and tool names.
        var replacement = configs[0]
        replacement.args[1] = "replacement"
        let updated = UUID()
        let reloaded = await manager.connect([replacement], revision: updated)
        let stale = await manager.call(target, arguments: [:])
        XCTAssertThrowsError(try stale.get())
        let fresh = try XCTUnwrap(MCPCallTarget(name, in: reloaded.tools, revision: updated))
        let current = await manager.call(fresh, arguments: [:])
        XCTAssertEqual(try current.get(), "replacement")
        await manager.stopAll()
    }

    func testElicitationDefaultsAndNumericValidity() throws {
        let properties: [String: Any] = ["size": ["type": "number"],
                                         "enabled": ["type": "boolean", "default": true],
                                         "mode": ["type": "string", "enum": ["one", "two"]]]
        let schema: [String: Any] = ["properties": properties, "required": ["size"]]
        let request = try XCTUnwrap(MCPElicitationRequest.make(serverName: "fixture", params: ["requestedSchema": schema]))
        let fields = Dictionary(uniqueKeysWithValues: request.fields.map { ($0.name, $0) })
        XCTAssertEqual(fields["enabled"]?.initialValue, "true")
        XCTAssertEqual(fields["mode"]?.initialValue, "one")
        let size = try XCTUnwrap(fields["size"])
        XCTAssertTrue(size.accepts("3.5"))
        for invalid in ["", "NaN", "infinity", "xyz"] { XCTAssertFalse(size.accepts(invalid)) }
    }

    @MainActor
    func testRemoteLoopbackLifecycleAcknowledgementsAndRotation() async throws {
        let suite = "TalosTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = RemoteServer(defaults: defaults, loopbackOnly: true)
        let session = URLSession(configuration: .ephemeral)
        defer { server.stop(); session.invalidateAndCancel() }
        var received: [String] = []
        var stops = 0, compactions = 0
        server.statusProvider = { ["project": "Remote fixture"] }
        server.onText = { text in
            guard text != "reject" else { return false }
            received.append(text)
            return true
        }
        server.onStop = { stops += 1 }
        server.onCompact = { compactions += 1 }
        func ready() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !server.running && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(15))
            }
            XCTAssertTrue(server.running)
        }
        @discardableResult
        func check(_ path: String, _ code: Int, key: String? = nil, body: String? = nil) async throws -> String {
            let address = try XCTUnwrap(server.url.flatMap(URL.init(string:)))
            guard address.host == "127.0.0.1", let port = address.port else { throw URLError(.badURL) }
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)" + path))
            var request = URLRequest(url: url, timeoutInterval: 4)
            if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
            if let body {
                request.httpMethod = "POST"
                request.httpBody = Data(body.utf8)
            }
            let (data, response) = try await session.data(for: request)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            XCTAssertEqual(http.statusCode, code)
            XCTAssertEqual(http.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            return String(decoding: data, as: UTF8.self)
        }
        server.setEnabled(true)
        try await ready()
        let key = server.token
        let page = try await check("/", 200)
        XCTAssertFalse(page.contains(key))
        try await check("/api/status", 401)
        try await check("/api/send", 401, body: #"{"text":"discard"}"#)
        let status = try await check("/api/status", 200, key: key)
        XCTAssertTrue(status.contains("Remote fixture"))
        try await check("/api/send", 400, key: key, body: #"{"text":"  "}"#)
        try await check("/api/send", 409, key: key, body: #"{"text":"reject"}"#)
        try await check("/api/send", 202, key: key, body: #"{"text":"café 🌱"}"#)
        try await check("/api/compact", 200, key: key, body: "")
        try await check("/api/stop", 200, key: key, body: "")
        server.regenerateToken()
        try await ready()
        try await check("/api/stop", 401, key: key, body: "")
        try await check("/api/status", 200, key: server.token)
        XCTAssertEqual(received, ["café 🌱"])
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(compactions, 1)
        server.setEnabled(false)
        XCTAssertFalse(server.running)
        XCTAssertNil(server.url)
    }

    func testRemoteFramingHandlesFragmentsAndRejectsInvalidLengths() {
        let prefix = "POST /api/send HTTP/1.1\r\nContent-Length: "
        let header = prefix + "3"
        XCTAssertEqual(RemoteServer.parse(Data((header + "\r\n\r\nhi").utf8)), .incomplete)
        XCTAssertEqual(RemoteServer.parse(Data((header + "\r\n\r\nhi!").utf8)), .request(header, Data("hi!".utf8)))
        for value in ["-4", "3\r\nContent-Length: 3", "abc", "2000000", "2\r\nTransfer-Encoding: chunked"] {
            XCTAssertEqual(RemoteServer.parse(Data((prefix + value + "\r\n\r\n").utf8)), .invalid)
        }
        XCTAssertEqual(RemoteServer.parse(Data(repeating: 65, count: 16_385)), .invalid)
    }

    func testHookPumpsAllPipesAndKeepsJSONDecisionSeparateFromDiagnostics() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let command = #"""
/usr/bin/python3 -c 'import json, sys
sys.stderr.write("warning"*40000)
sys.stderr.flush()
payload = json.load(sys.stdin)
print(json.dumps({"decision": "block", "reason": str(len(payload["tool_arguments"]["content"]))}))'
"""#
        let hook = HookDefinition(name: "guard", event: .preToolUse, command: command, timeout: 6)
        let tool = ToolCall(name: "write_file", arguments: ["content": .string(String(repeating: "x", count: 300_000))])
        let result = await HookRunner.run(hook, event: hook.event, workspace: fixture.root, sessionID: UUID(), tool: tool)
        XCTAssertFalse(result.timedOut)
        XCTAssertTrue(result.blocked)
        XCTAssertEqual(result.reason, "300000")
        XCTAssertLessThan(result.output.count, 8_100)
    }

    func testHookTimeoutAndCancellationInterruptUnconsumedInput() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let hook = HookDefinition(name: "wait", event: .preToolUse, command: "exec /bin/sleep 10", timeout: 1)
        let call = ToolCall(name: "write_file", arguments: ["content": .string(String(repeating: "x", count: 300_000))])
        let result = await HookRunner.run(hook, event: hook.event, workspace: fixture.root, sessionID: UUID(), tool: call)
        XCTAssertTrue(result.timedOut)
        XCTAssertTrue(result.blocked)
        let task = Task { await HookRunner.run(hook, event: hook.event, workspace: fixture.root, sessionID: UUID(), tool: call) }
        try await Task.sleep(for: .milliseconds(80))
        task.cancel()
        let cancelled = await task.value
        XCTAssertFalse(cancelled.timedOut)
        XCTAssertTrue(cancelled.blocked)
    }
}

extension PluginAndMCPTests {
    func testDocumentCreationPreservesExistingFilesAndNestedExtensions() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let file = try DocumentWriter.create(name: "folder.v1/notes", format: "md", content: "original", in: fixture.root)
        XCTAssertEqual(file.lastPathComponent, "notes.md")
        XCTAssertThrowsError(try DocumentWriter.create(name: "folder.v1/notes.md", format: "md", content: "new", in: fixture.root))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), ["notes.md"])
    }
}

extension PluginAndMCPTests {
    func testCDPTargetRequiresAPageAndUnambiguousExpectedURL() throws {
        let url = URL(string: "ws://127.0.0.1:9222/devtools/page/fixture")!
        let worker = CDPTarget(id: "worker", title: "", url: "https://fixture.invalid/a", type: "worker", webSocketURL: url)
        let a = CDPTarget(id: "a", title: "", url: "https://fixture.invalid/a", type: "page", webSocketURL: url)
        let b = CDPTarget(id: "b", title: "", url: "https://fixture.invalid/a?draft=1", type: "page", webSocketURL: url)
        XCTAssertThrowsError(try CDPController.pageTarget(in: [worker], expectedURL: nil))
        XCTAssertEqual(try CDPController.pageTarget(in: [worker, a, b], expectedURL: nil).id, a.id)
        XCTAssertEqual(try CDPController.pageTarget(in: [worker, a, b], expectedURL: b.url).id, b.id)
        XCTAssertThrowsError(try CDPController.pageTarget(in: [worker, b], expectedURL: a.url))
        XCTAssertThrowsError(try CDPController.pageTarget(in: [a, a], expectedURL: a.url))
    }

    func testCDPDoesNotExposeSensitiveInputLabels() {
        let rows = ["password", "PASSWORD", "hidden", "text"].map {
            ["tag": "input", "type": $0, "text": "fixture"]
        }
        let page = CDPClient.decodeSnapshot(["elements": rows])
        XCTAssertEqual(page.elements.map(\.text), ["", "", "", "fixture"])
    }
}
