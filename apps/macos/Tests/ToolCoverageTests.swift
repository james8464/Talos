import XCTest
import CoreGraphics
import TalosToolParser

final class ToolCoverageTests: XCTestCase {
    func testZeroAndNegativeDiagnosticLimitsDoNotStartAServer() async {
        let manager = LSPManager()
        for limit in [0, Int.min] {
            let result = await manager.diagnostics(paths: ["missing.swift"], limit: limit)
            XCTAssertTrue(result.results.isEmpty && result.failures.isEmpty)
        }
    }

    func testBrowserPositionsHandleOtherDisplaysAndInvalidFrames() {
        XCTAssertEqual(BrowserElement.positionDescription(CGPoint(x: -13.75, y: 42.9)), "-13,42")
        XCTAssertEqual(BrowserElement.positionDescription(CGPoint(x: CGFloat.nan, y: 0)), "unknown")
        XCTAssertEqual(BrowserElement.positionDescription(CGPoint(x: 1, y: CGFloat.infinity)), "unknown")
        XCTAssertEqual(BrowserElement.positionDescription(CGPoint(x: CGFloat.greatestFiniteMagnitude, y: 0)), "unknown")
    }

    private func runner(_ fixture: TestWorkspace, sandbox: SandboxMode = .workspaceWrite,
                        shell: Bool = true, files: Bool = true, web: Bool = false,
                        browser: Bool = false, readOnly: Bool = false) -> ToolRunner {
        var context = ToolContext(workspace: fixture.root.path, sandbox: sandbox, network: web,
                                  enabledShell: shell, enabledFileEdits: files, enabledComputerUse: false,
                                  enabledWeb: web, enabledBrowser: browser, enabledPlan: true, skills: [], mcpTools: [])
        context.readOnly = readOnly
        context.trackFileWrites = true
        return ToolRunner(context: context)
    }

    @discardableResult
    private func invoke(_ tool: ToolRunner, _ name: String, _ args: [String: ToolValue] = [:],
                        _ status: ToolStatus = .succeeded, containing text: String? = nil,
                        file: StaticString = #filePath, line: UInt = #line) async -> ToolResult {
        let result = await tool.run(ToolCall(name: name, arguments: args))
        XCTAssertEqual(result.status, status, result.output, file: file, line: line)
        if let text { XCTAssertTrue(result.output.contains(text), result.output, file: file, line: line) }
        return result
    }

    func testLanguageDetectionDirectoryScopeAndUnsupportedActions() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let tool = runner(fixture)
        for language in LSPLanguage.allCases {
            for ext in language.extensions {
                XCTAssertEqual(LSPLanguage.detect(path: "input." + ext.uppercased()), language)
            }
        }
        try fixture.write("notes.txt", "not source")
        try fixture.write("vendor/ignore.c", "invalid")
        await invoke(tool, "lsp", containing: "No source files")
        try fixture.write("src/code.py", "")
        let candidates = await LSPManager.shared.candidateFiles(in: fixture.root, limit: 1)
        XCTAssertEqual(candidates, [fixture.root.resolvingSymlinksInPath().appendingPathComponent("src/code.py").path])
        for action in ["symbols", "code_actions", "apply_code_action", "format"] {
            await invoke(tool, "lsp", ["action": .string(action)], .failed, containing: "requires a file path")
        }
        await invoke(tool, "lsp", ["file": .string("missing.c")], .failed, containing: "No file")
        await invoke(tool, "lsp", ["action": .string("rename")], .failed, containing: "Unknown")
        await invoke(tool, "lsp", ["action": .string("apply"), "path": .string("notes.txt")],
                     .failed, containing: "requires a title")
        for action in ["diagnostics", "symbols", "code_actions", "apply", "format"] {
            await invoke(tool, "lsp", ["action": .string(action), "file": .string("notes.txt"), "title": .string("Fix")],
                         .failed, containing: "No language server")
        }
        var context = tool.context
        context.enabledLSP = false
        await invoke(ToolRunner(context: context), "lsp", [:], .failed, containing: "disabled")
    }

    func testClangToolsReportDiagnosticsSymbolsQuickFixesAndReversibleFormatting() async throws {
        guard LSPManager.executable(named: "clangd") != nil else { throw XCTSkip("clangd unavailable") }
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        addTeardownBlock { await LSPManager.shared.stopAll() }
        let tool = runner(fixture)
        let source = fixture.root.appendingPathComponent("main.c")
        try fixture.write("compile_commands.json", "[]")
        try fixture.write("main.c", "int value = 1\n")
        let diagnostics = await invoke(tool, "lsp", ["path": .string("main.c")], containing: "1 error")
        XCTAssertTrue(diagnostics.output.contains("error:"), diagnostics.output)
        let repeated = await invoke(tool, "lsp", ["path": .string("main.c")], containing: "1 error")
        XCTAssertEqual(diagnostics.output, repeated.output)
        let position: [String: ToolValue] = ["file": .string("main.c"), "action": .string("code_actions"),
                                             "line": .number(1), "character": .number(14)]
        let actions = await invoke(tool, "lsp", position)
        var apply = position
        apply["action"] = .string("apply")
        apply["title"] = .string("Does not exist")
        await invoke(tool, "lsp", apply, .failed, containing: "No code action")
        // clangd versions vary between command-only and inline edits.
        if let first = actions.output.components(separatedBy: "\n").dropFirst().first {
            let title = String(first.dropFirst(3)).components(separatedBy: " [").first ?? ""
            apply["title"] = .string(title.replacingOccurrences(of: " (no edit; editor command only)", with: ""))
            if first.contains("editor command only") {
                await invoke(tool, "lsp", apply, .failed, containing: "no workspace edit")
            } else {
                let fixed = await invoke(tool, "lsp", apply, containing: "Applied")
                XCTAssertNotNil(fixed.editChanges)
                XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "int value = 1;\n")
            }
        }
        try fixture.write("main.c", "int  value=1;\n")
        let format: [String: ToolValue] = ["file": .string("main.c"), "action": .string("FORMAT")]
        let formatted = await invoke(tool, "lsp", format, containing: "Formatted")
        XCTAssertNotNil(formatted.editChanges)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "int value = 1;\n")
        let unchanged = await invoke(tool, "lsp", format, containing: "No formatting changes")
        XCTAssertNil(unchanged.editChanges)
        await invoke(tool, "lsp", ["file": .string("main.c"), "action": .string("symbols")], containing: "value")
        await invoke(tool, "lsp", ["file": .string("main.c")], containing: "No diagnostics")
    }

    func testDocumentChangesValidateAllOperationsAndPreserveInsertOrder() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent("source.c")
        try fixture.write("source.c", "first\rsecond\r\n")
        let target = try EditHistory.TextEdit(file: file, in: fixture.root)
        let point = ["line": 1, "character": 0]
        let edits = ["😀", "é"].map { ["newText": $0, "range": ["start": point, "end": point]] as [String: Any] }
        let operation: [String: Any] = ["textDocument": ["uri": file.absoluteString], "edits": edits]
        XCTAssertThrowsError(try LSPManager.applyWorkspaceEdit(
            ["documentChanges": [operation, ["kind": "delete", "uri": file.absoluteString]]], target: target))
        XCTAssertThrowsError(try LSPManager.applyWorkspaceEdit(["documentChanges": [operation], "changes": [:]], target: target))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first\rsecond\r\n")
        let result = try LSPManager.applyWorkspaceEdit(["documentChanges": [operation]], target: target)
        XCTAssertEqual(result.edits, 2)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first\r😀ésecond\r\n")
    }

    /// A local, framed JSON-RPC peer. Read one message before each reply so
    /// timing never determines whether the client's continuation is installed.
    private func server(_ fixture: TestWorkspace, replies: [String]) -> LSPServer {
        var script = #"""
        read_message() {
            IFS= read -r header && IFS= read -r blank || exit 0
            count=$(printf '%s' "$header" | /usr/bin/tr -cd '0-9')
            /bin/dd bs=1 count="$count" 2>/dev/null >/dev/null || exit 1
        }
        """#
        for reply in replies {
            script += "\nread_message\n"
            if !reply.isEmpty {
                script += "printf 'Content-Length: \(reply.utf8.count)\\r\\n\\r\\n%s' '\(reply)'\n"
            }
        }
        // Keep stdout open until the client closes stdin. Redirecting the
        // shell's own stdout would look like a server crash to LSPServer.
        script += "\nwhile read_message; do :; done"
        return LSPServer(language: .c, root: fixture.root, executable: URL(fileURLWithPath: "/bin/sh"),
                         arguments: ["-c", script])
    }

    private let initialized = #"{"id":1,"jsonrpc":"2.0","result":{}}"#

    func testLanguageServerDiagnosticKindsAndInvalidWirePositions() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("sample.c", "int total;\n")
        let source = fixture.root.appendingPathComponent("sample.c").resolvingSymlinksInPath()
        let notification = #"""
        {"method":"textDocument/publishDiagnostics","params":{"uri":"\#(source.absoluteString)","version":1,
        "diagnostics":[{"severity":1,"range":{"start":{"line":0,"character":4}},"message":"one","code":7},
                       {"severity":2,"range":{"start":{"line":-4,"character":9223372036854775807}},"code":"W1"},
                       {"severity":3,"range":{"start":{"line":0,"character":0}}},
                       {"severity":4,"range":{"start":{"line":0,"character":0}}},{"malformed":true}]}}
        """#
        let peer = server(fixture, replies: [initialized, "", notification])
        addTeardownBlock { await peer.shutdown() }
        try await peer.start()
        let results = try await peer.diagnostics(path: source.path, timeout: 3)
        XCTAssertEqual(results.map(\.severityLabel), ["error", "warning", "info", "hint"])
        XCTAssertEqual(results.map(\.column), [5, 1, 1, 1])
        XCTAssertEqual(results.compactMap(\.code), ["7", "W1"])
    }

    func testMalformedLanguageServerReplyReleasesInitializationRequest() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let peer = LSPServer(language: .c, root: fixture.root, executable: URL(fileURLWithPath: "/bin/sh"),
                             arguments: ["-c", #"printf 'Content-Length: -1\r\n\r\n'; while read -r line; do :; done"#])
        addTeardownBlock { await peer.shutdown() }
        do {
            try await peer.start()
            XCTFail("Invalid message length was accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("exited"), error.localizedDescription) }
    }

    func testLanguageServerHandlesFlatAndNestedSymbols() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("main.c", "\n\nint a;\n")
        let peer = server(fixture, replies: [initialized, "", "", #"""
        {"id":2,"jsonrpc":"2.0","result":[
          {"name":"a","kind":13,"location":{"range":{"start":{"line":2,"character":4}}}},
          {"name":"B","kind":5,"range":{"start":{"line":9223372036854775807,"character":-5}},"children":[{"name":"c","kind":6,"selectionRange":{"start":{"line":1,"character":3}}}]}
        ]}
        """#])
        addTeardownBlock { await peer.shutdown() }
        try await peer.start()
        let symbols = try await peer.symbols(path: fixture.root.appendingPathComponent("main.c").path)
        XCTAssertEqual(symbols.map(\.line), [3, 1, 2])
        XCTAssertEqual(symbols.map(\.column), [5, 1, 4])
        XCTAssertEqual(symbols.map(\.name), ["a", "B", "  c"])
        XCTAssertEqual(symbols.map(\.kind), ["variable", "class", "method"])
    }

    func testLanguageServerTimeoutAndClosedState() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("main.c", "")
        let path = fixture.root.appendingPathComponent("main.c").path
        let peer = server(fixture, replies: [initialized, "", #"{"id":2,"error":{"message":"unknown method"}}"#])
        addTeardownBlock { await peer.shutdown() }
        try await peer.start()
        do {
            _ = try await peer.request("invalid", [:])
            XCTFail("Unexpected success")
        } catch { XCTAssertEqual(error.localizedDescription, "unknown method") }
        do {
            _ = try await peer.request("unanswered", [:], timeout: 0.05)
            XCTFail("Expected request timeout")
        } catch {
            guard case LSPError.timeout(let message) = error else { return XCTFail("Request: \(error)") }
            XCTAssertTrue(message.contains("unanswered"))
        }
        do {
            _ = try await peer.diagnostics(path: path, timeout: 0.05)
            XCTFail("Expected diagnostics timeout")
        } catch {
            guard case LSPError.timeout(let message) = error else { return XCTFail("Diagnostics: \(error)") }
            XCTAssertTrue(message.contains("main.c"))
        }
        await peer.shutdown()
        do {
            _ = try await peer.request("afterClose", [:])
            XCTFail("Expected closed session")
        } catch { XCTAssertTrue(error.localizedDescription.contains("not running")) }
    }

    func testLanguageServerCancelsOutstandingRequestsAndDiagnosticWaiters() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("main.c", "")
        let path = fixture.root.appendingPathComponent("main.c").path
        let peer = server(fixture, replies: [initialized])
        addTeardownBlock { await peer.shutdown() }
        try await peer.start()
        let diagnostics = Task {
            do { _ = try await peer.diagnostics(path: path, timeout: 5); return false }
            catch { return error is CancellationError }
        }
        let request = Task {
            do { _ = try await peer.request("slow", [:], timeout: 5); return false }
            catch { return error is CancellationError }
        }
        try await Task.sleep(for: .milliseconds(50))
        diagnostics.cancel()
        request.cancel()
        let cancelledDiagnostics = await diagnostics.value
        let cancelledRequest = await request.value
        XCTAssertTrue(cancelledDiagnostics)
        XCTAssertTrue(cancelledRequest)
    }

    func testUnusableInputsAndPermissionChecksDoNotDispatchTools() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let restricted = runner(fixture, shell: false, files: false)
        for name in ["shell", "terminal", "background_task", "computer", "browser", "browser_cdp",
                     "create_document", "write_file", "web_search", "web_fetch"] {
            await invoke(restricted, name, [:], .failed, containing: "disabled")
        }
        let readOnly = runner(fixture, readOnly: true)
        for name in ["discover_tools", "terminal", "background_task", "write_file", "create_document"] {
            await invoke(readOnly, name, [:], .denied)
        }
        let tool = runner(fixture, web: true, browser: true)
        for name in ["read_file", "read_skill", "write_file", "view_image", "create_document",
                     "web_fetch", "web_search", "shell", "browser", "search_files", "search_codebase"] {
            await invoke(tool, name, [:], .failed, containing: "requires")
        }
        for action in ["click", "navigate", "type", "key", "unknown"] {
            await invoke(tool, "browser", ["action": .string(action)], .failed, containing: "browser")
        }
        await invoke(tool, "read_skill", ["name": .string("not installed")], .failed)
        await invoke(tool, "no_such_tool", [:], .failed, containing: "Unknown")
        await invoke(tool, "lsp", ["file": .string("file\0.c")], .failed, containing: "null bytes")
        await invoke(tool, "web_fetch", ["url": .string("file:///notes")], .failed, containing: "HTTP")
    }

    func testPromptOnlyOffersLanguageServerEditsToWritableTasks() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let research = ToolPrompt.system(context: runner(fixture, readOnly: true).context)
        XCTAssertTrue(research.contains("code_actions"))
        for command in ["apply_code_action", "format (file)", "- terminal:", "- shell:", "- background_task:"] {
            XCTAssertFalse(research.contains(command), command)
        }
        let sandboxed = ToolPrompt.system(context: runner(fixture, sandbox: .readOnly).context)
        XCTAssertFalse(sandboxed.contains("apply_code_action"))
        XCTAssertTrue(sandboxed.contains("- terminal:"))
        let writable = ToolPrompt.system(context: runner(fixture, web: true).context)
        for command in ["apply_code_action", "format (file)", "- web_search:", "- web_fetch:"] {
            XCTAssertTrue(writable.contains(command), command)
        }
    }

    func testShortcutParsingRejectsMalformedChordsWithoutSendingKeys() throws {
        for invalid in ["", "cmd++x", "cmd+x+", "+delete", "meta+z", "ctrl+", "command+unknown"] {
            XCTAssertNil(ToolRunner.parseKey(invalid), invalid)
        }
        let shortcut = try XCTUnwrap(ToolRunner.parseKey("Command + Shift + Alt + CTRL + F12"))
        XCTAssertEqual(shortcut.code, 111)
        XCTAssertEqual(shortcut.flags, [.maskCommand, .maskShift, .maskAlternate, .maskControl])
        XCTAssertEqual(ToolRunner.parseKey("cmd+[")?.code, 33)
        XCTAssertEqual(ToolRunner.parseKey("NUMPAD Enter")?.code, 76)
    }

    @MainActor
    func testUnresponsiveOCRStopsWaitingWithoutStackingWorkers() async throws {
        for cancel in [false, true] {
            let gate = RecognitionGate()
            let started = expectation(description: "Vision entered its non-cancellable operation")
            let recognition = BrowserTextRecognition()
            let read = Task {
                await recognition.read(timeout: cancel ? .seconds(10) : .milliseconds(30)) {
                    await gate.hold(started)
                }
            }
            await fulfillment(of: [started], timeout: 3)
            if cancel { read.cancel() }
            let result = await read.value
            XCTAssertTrue(result.contains(cancel ? "cancelled" : "timed out"), result)
            XCTAssertTrue(recognition.inFlight)
            let skipped = await recognition.read {
                XCTFail("A second OCR worker started while the first was still running")
                return "wrong page"
            }
            XCTAssertTrue(skipped.contains("previous request"))
            gate.release()
            let deadline = ContinuousClock.now + .seconds(3)
            while recognition.inFlight && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(recognition.inFlight)
            let next = await recognition.read { "fresh page" }
            XCTAssertEqual(next, "fresh page")
        }
    }

    func testReadFileRejectsDirectoriesBinaryOversizedDataAndMalformedOffsets() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let tool = runner(fixture)
        let path: [String: ToolValue] = ["path": .string("file")]
        let file = fixture.root.appendingPathComponent("file")
        await invoke(tool, "read_file", path, .failed, containing: "Could not read")
        await invoke(tool, "read_file", ["path": .string(".")], .failed, containing: "regular file")
        try Data(repeating: 65, count: 2_000_001).write(to: file)
        await invoke(tool, "read_file", path, .failed, containing: "larger")
        for bytes in [Data([0]), Data([0xff])] {
            try bytes.write(to: file)
            await invoke(tool, "read_file", path, .failed, containing: "UTF-8")
        }
        try Data().write(to: file)
        await invoke(tool, "read_file", path, containing: "(0 lines)")
        await invoke(tool, "read_file", ["path": .string("file"), "start_byte": .number(2)], .failed, containing: "empty")
        try fixture.write("file", "first\nsecond\n")
        for key in ["start_line", "end_line", "start_byte"] {
            for bad: ToolValue in [.string("second"), .number(1.75), .bool(true), .number(-1)] {
                await invoke(tool, "read_file", ["path": .string("file"), key: bad], .failed, containing: key)
            }
        }
        await invoke(tool, "read_file", ["path": .string("file"), "start_line": .string("2"), "end_line": .number(1)],
                     .failed, containing: "at least")
        await invoke(tool, "write_file", ["path": .string("file"), "content": .string("new"), "append": .bool(true)],
                     .failed, containing: "accepts only")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first\nsecond\n")
    }

    func testCreateDocumentHandlesExtensionsAndRejectsRedirectsAndDuplicates() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let tool = runner(fixture, sandbox: .fullAccess)
        let doc = fixture.root.appendingPathComponent("sub/notes.md")
        let created = await invoke(tool, "create_document", ["path": .string("sub/notes"), "content": .string("# Notes")])
        XCTAssertEqual(created.attachmentPath, doc.path)
        let absolute = fixture.root.appendingPathComponent("second.txt")
        await invoke(tool, "create_document", ["path": .string(absolute.path), "content": .string("text")])
        XCTAssertEqual(try String(contentsOf: absolute, encoding: .utf8), "text")
        for invalid in [doc.path, "/outside.txt", "../outside.txt", "folder/"] {
            await invoke(tool, "create_document", ["path": .string(invalid), "content": .string("new")], .failed)
        }
        XCTAssertEqual(try String(contentsOf: doc, encoding: .utf8), "# Notes")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("outside.txt").path))
        await invoke(runner(fixture, sandbox: .readOnly), "create_document",
                     ["path": .string("new"), "content": .string("denied")], .failed, containing: "read-only")
    }

    func testSemanticToolsBuildCacheAndRespectPathFilters() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        var tool = runner(fixture)
        tool.semanticIndex = SemanticIndex(cacheDirectory: fixture.root.appendingPathComponent(".cache"))
        try fixture.write("src/Groups.swift", "// Count current members of this group, ignoring any archived accounts.\nfunc countMembers() -> Int { 2 }\n")
        try fixture.write("other/Colors.swift", "// A list of available background colors for each customizable theme.\nlet colors = [\"blue\"]\n")
        let status: [String: ToolValue] = ["action": .string("status")]
        let initial = await invoke(tool, "search_codebase", status, containing: "Built: never")
        if initial.output.contains("Embedding: unavailable") {
            await invoke(tool, "search_codebase", ["query": .string("count members")], .failed, containing: "unavailable")
            return
        }
        await invoke(tool, "search_codebase", ["action": .string("rebuild")], containing: "Files: 2")
        let hit = await invoke(tool, "search_codebase",
                               ["text": .string("count members"), "path": .string("src"), "limit": .number(1)],
                               containing: "src/Groups.swift:1-")
        XCTAssertFalse(hit.output.contains("Colors.swift"))
        await invoke(tool, "search_codebase", ["query": .string("count members"), "path": .string("unknown")],
                     containing: "No semantic matches")
        var context = tool.context
        context.enabledSemanticIndex = false
        await invoke(ToolRunner(context: context), "search_codebase", status, .failed, containing: "disabled")
    }

    func testBackgroundTaskLifecycleAndWorkspaceIsolation() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let other = try TestWorkspace()
        defer { other.remove() }
        let store = BackgroundCommands(storageURL: nil)
        var tool = runner(fixture), unrelated = runner(other)
        tool.backgroundCommands = store
        unrelated.backgroundCommands = store
        await invoke(tool, "background_task", containing: "No background")
        await invoke(tool, "background_task", ["action": .string("bad")], .failed, containing: "Use background_task")
        await invoke(tool, "background_task", ["action": .string("start")], .denied)
        await invoke(tool, "background_task", ["action": .string("start"), "command": .string("")], .failed)
        let started = await invoke(tool, "background_task", ["action": .string("start"), "command": .string("exec /bin/sleep 15")],
                                   containing: "started")
        let jobs = await store.list(workspace: fixture.root.path)
        let id = try XCTUnwrap(jobs.first?.id)
        addTeardownBlock { _ = await store.stop(id, workspace: fixture.root.path) }
        XCTAssertTrue(started.output.contains(id.uuidString))
        let read: [String: ToolValue] = ["action": .string("read"), "id": .string(id.uuidString)]
        let stop: [String: ToolValue] = ["action": .string("stop"), "id": .string(id.uuidString)]
        await invoke(tool, "background_task", containing: id.uuidString)
        await invoke(unrelated, "background_task", stop, .failed, containing: "not found")
        await invoke(tool, "background_task", read, containing: "running")
        await invoke(tool, "background_task", stop, containing: "Stop requested")
        await invoke(tool, "background_task", stop, .failed, containing: "already ended")
        await invoke(tool, "background_task", read, containing: "stopped")
    }

    func testTerminalToolRetainsInteractiveInputAndClosesEvenAfterWorkspaceRemoval() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        addTeardownBlock { await TerminalManager.shared.close(for: fixture.root.path) }
        let tool = runner(fixture)
        await invoke(tool, "terminal", [:], .failed, containing: "requires a command")
        await invoke(tool, "terminal", ["action": .string("send")], .failed, containing: "requires text")
        await invoke(tool, "terminal", ["action": .string("bad")], .failed, containing: "Unknown terminal")
        let waiting: [String: ToolValue] = ["command": .string("read choice; printf 'got=<%s>' \"$choice\""),
                                            "timeout_seconds": .number(1)]
        await invoke(tool, "terminal", waiting, .failed, containing: "still running")
        await invoke(tool, "terminal", ["command": .string("true")], .failed, containing: "already running")
        await invoke(tool, "terminal", ["action": .string("send"), "text": .string("yes")], containing: "3 characters")
        var output = ""
        for _ in 0..<40 {
            let result = await invoke(tool, "terminal", ["action": .string("read")])
            output += result.output
            if output.contains("got=<yes>") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(output.contains("got=<yes>"), output)
        await invoke(tool, "terminal", ["action": .string("interrupt")], containing: "Ctrl-C")
        fixture.remove()
        await invoke(tool, "terminal", ["action": .string("close")], containing: "closed")
    }

    func testWebFetchHandlesHTMLAndNetworkErrors() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        var tool = runner(fixture, web: true)
        tool.webSession = WebFixture.session()
        defer { tool.webSession?.invalidateAndCancel() }
        let response = await invoke(tool, "web_fetch", ["url": .string("https://example.test/page")],
                                    containing: "C++ & &lt;")
        XCTAssertFalse(response.output.contains("hidden"))
        XCTAssertTrue(response.output.contains("A \"quote\" < B > 'ok'"), response.output)
        await invoke(tool, "web_fetch", ["url": .string("https://example.test/503")],
                     .failed, containing: "returned an error")
        await invoke(tool, "web_fetch", ["url": .string("https://example.test/unavailable")], .failed)
    }

    func testWebSearchKeepsPlusSignsAndReturnsUsableAbsoluteLinks() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        var tool = runner(fixture, web: true)
        tool.webSession = WebFixture.session()
        defer { tool.webSession?.invalidateAndCancel() }
        let result = await invoke(tool, "web_search", ["query": .string("C++ & C")], containing: "C++ & C")
        XCTAssertTrue(result.output.contains("https://example.test/results?a=1&b=2"), result.output)
        XCTAssertFalse(result.output.contains("file:"))
        await invoke(tool, "web_search", ["query": .string("503")], .failed, containing: "returned an error")
        await invoke(tool, "web_search", ["query": .string("missing")], .failed, containing: "No results")
        await invoke(tool, "web_search", ["query": .string("unavailable")], .failed)
    }
}

/// Models a synchronous system call that cannot return immediately on cancel.
@MainActor
private final class RecognitionGate {
    private var continuation: CheckedContinuation<String, Never>?
    func hold(_ started: XCTestExpectation) async -> String {
        await withCheckedContinuation {
            continuation = $0
            started.fulfill()
        }
    }
    func release() {
        continuation?.resume(returning: "stale page")
        continuation = nil
    }
}

/// Handle every request in a private URLSession, including unexpected URLs.
private final class WebFixture: URLProtocol {
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WebFixture.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let html: String
        let status: Int
        switch (url.host, url.path, url.query) {
        case ("example.test", "/page", nil):
            status = 200
            html = #"<SCRIPT>hidden()</SCRIPT><Style>hidden</style><p>C++ &amp; &amp;lt;<BR>A &quot;quote&quot; &lt; B &gt; &#39;ok&#x27;&nbsp;</p>"#
        case ("html.duckduckgo.com", _, "q=C%2B%2B%20%26%20C"):
            status = 200
            html = #"<a href="//example.test/results?a=1&amp;b=2" class="result__a">C++ &amp; C</a><a class="result__a" href="file:///bad">bad</a>"#
        case ("html.duckduckgo.com", _, "q=missing"):
            status = 200
            html = "<div>No results</div>"
        case ("example.test", "/503", _), ("html.duckduckgo.com", _, "q=503"):
            status = 503
            html = #"<a class="result__a" href="/status">Provider error</a>"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(html.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
