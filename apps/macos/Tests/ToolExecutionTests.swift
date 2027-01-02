import XCTest
import Security
import LocalAuthentication
import TalosToolParser

final class ToolExecutionTests: XCTestCase {
    func testToolSummariesDescribeTargetsWithoutEchoingTypedText() {
        let typing = ToolCall(name: "browser_cdp", arguments: [
            "action": .string("type"), "selector": .string("#field"), "text": .string("private")
        ])
        XCTAssertEqual(typing.summary, "type #field 7 characters")
        let click = ToolCall(name: "browser_cdp", arguments: ["action": .string("click"), "text": .string("Save")])
        XCTAssertEqual(click.summary, "click Save")
        for (tool, label) in [
            "shell": "Run a shell command", "terminal": "run", "list_files": "Workspace",
            "search_files": "Search files", "read_skill": "Read a skill", "web_fetch": "Fetch a URL",
            "web_search": "Search the web", "update_plan": "Update the task plan", "remember": "Save a memory",
            "update_goal": "Update a goal", "subagent": "Delegate a subagent", "mcp__demo": "mcp__demo",
            "fanout": "Fan out 0 read-only tasks", "unknown": "unknown"
        ] {
            XCTAssertEqual(ToolCall(name: tool, arguments: [:]).summary, label, tool)
        }
    }

    func testAutomaticWriteVerificationRejectsInterveningChanges() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent("notes.txt")
        let capture = try XCTUnwrap(EditHistory.prepare(file: file, in: fixture.root))
        let expected = Data("saved".utf8)
        XCTAssertThrowsError(try capture.verifyWrite(in: fixture.root, written: expected))
        try expected.write(to: file)
        let verified = try XCTUnwrap(capture.verifyWrite(in: fixture.root, written: expected))
        XCTAssertEqual(verified.after["notes.txt"]?.size, expected.count)
        try fixture.write("notes.txt", "other")
        XCTAssertThrowsError(try capture.verifyWrite(in: fixture.root, written: expected))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "other")
        XCTAssertNil(try capture.verifyWrite(in: fixture.root, written: Data(count: 262145)))
    }

    func testTargetedReplacementPreservesOtherBytesPermissionsAndUndo() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        var context = runner(fixture.root).context
        context.trackFileWrites = true
        let tool = ToolRunner(context: context)
        let path = fixture.root.appendingPathComponent("script.sh")
        let original = "#!/bin/sh\r\nprintf '🥕'\r\n"
        try fixture.write("script.sh", original)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        let call = ToolCall(name: "write_file", arguments: [
            "path": .string("script.sh"), "old_text": .string("🥕"), "content": .string("🫛")
        ])
        XCTAssertTrue(ToolRunner.requiresApproval(call))
        XCTAssertTrue(call.summary.contains("🥕") && call.summary.contains("🫛"))
        let result = await tool.run(call)
        XCTAssertEqual(result.status, .succeeded, result.output)
        XCTAssertNotNil(result.fileWriteCheckpoint)
        XCTAssertEqual(try Data(contentsOf: path), Data("#!/bin/sh\r\nprintf '🫛'\r\n".utf8))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: path.path))
        var history = EditHistory()
        history.record(result, turnID: UUID())
        try history.undo(in: fixture.root)
        XCTAssertEqual(try Data(contentsOf: path), Data(original.utf8))
    }

    func testTargetedReplacementRejectsMissingMalformedAmbiguousAndOverlappingMatches() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("file", "aaaa")
        for old: ToolValue in [.string(""), .null, .bool(false), .string("ab"), .string("a"), .string("aaa")] {
            let result = await runner(fixture.root).run(ToolCall(name: "write_file", arguments: [
                "path": .string("file"), "old_text": old, "content": .string("wrong")
            ]))
            XCTAssertEqual(result.status, .failed, result.output)
            XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("file"), encoding: .utf8), "aaaa")
        }
    }

    func testLanguageServerValidatesAllTargetsRangesAndFileVersionsBeforeWriting() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let source = fixture.root.appendingPathComponent("file.c")
        let other = fixture.root.appendingPathComponent("other.c")
        try fixture.write("file.c", "😀ok\r\n123\n")
        try fixture.write("other.c", "untouched")
        let target = try EditHistory.TextEdit(file: source, in: fixture.root)
        func change(_ start: Int, _ end: Int, line: Int = 0, text: String = "x") -> [String: Any] {
            ["range": ["start": ["line": line, "character": start], "end": ["line": line, "character": end]], "newText": text]
        }
        func apply(_ edits: [[String: Any]], alsoOther: Bool = false) throws {
            var changes = [source.absoluteString: edits]
            if alsoOther { changes[other.absoluteString] = [change(0, 1)] }
            _ = try LSPManager.applyWorkspaceEdit(["changes": changes], target: target)
        }
        XCTAssertThrowsError(try apply([change(2, 3)], alsoOther: true))
        XCTAssertThrowsError(try apply([change(0, 1)]))
        XCTAssertThrowsError(try apply([change(2, 4), change(3, 4)]))
        XCTAssertThrowsError(try apply([change(2, 3), change(4, Int.max)]))
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "😀ok\r\n123\n")
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), "untouched")
        try apply([change(2, 4), change(1, 2, line: 1, text: "🍒")])
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "😀x\r\n1🍒3\n")
        XCTAssertThrowsError(try apply([change(0, 2)]))
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "😀x\r\n1🍒3\n")
    }

    func testBrowserShortcutsPinOnlySupportedForegroundApplications() {
        for action in ["key", "reload", "back", "forward"] {
            let call = ToolCall(name: "browser", arguments: ["action": .string(action)])
            XCTAssertTrue(call.requiresKeyboardTarget)
            XCTAssertTrue(DesktopApprovalFocus.matchesTarget(call, bundleID: "com.apple.Safari", name: "Safari"))
            XCTAssertFalse(DesktopApprovalFocus.matchesTarget(call, bundleID: "com.apple.Safari.other", name: "Safari"))
            XCTAssertFalse(DesktopApprovalFocus.matchesTarget(call, bundleID: nil, name: "Chrome"))
        }
        let call = ToolCall(name: "browser", arguments: ["action": .string("back"), "expected_app": .string("Google Chrome")])
        XCTAssertFalse(DesktopApprovalFocus.matchesTarget(call, bundleID: "com.apple.Safari", name: "Safari"))
    }

    func testNetworkSettingAppliesToFullAccessWebTools() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let context = ToolContext(workspace: fixture.root.path, sandbox: .fullAccess, network: false,
            enabledShell: false, enabledFileEdits: true, enabledComputerUse: false, enabledWeb: true,
            enabledBrowser: false, enabledPlan: true, skills: [], mcpTools: [])
        for name in ["web_fetch", "web_search"] {
            let result = await ToolRunner(context: context).run(ToolCall(name: name, arguments: [:]))
            XCTAssertEqual(result.status, .failed)
            XCTAssertTrue(result.output.contains("Network access is disabled"))
            XCTAssertFalse(ToolPrompt.system(context: context).contains("- \(name):"))
        }
    }

    func testBackgroundKeychainRequestsNeverAskForAuthentication() throws {
        let key = kSecUseAuthenticationContext as String
        XCTAssertNil(try Keychain.query(account: "fixture", interactive: true)[key])
        do {
            let query = try Keychain.query(account: "mcp-oauth-fixture")
            let context = try XCTUnwrap(query[key] as? LAContext)
            XCTAssertTrue(context.interactionNotAllowed)
        } catch let error as NSError {
            XCTAssertEqual(error.domain, NSOSStatusErrorDomain)
            XCTAssertEqual(error.code, Int(errSecInteractionNotAllowed))
        }
    }

    func testRepeatedFailureRequiresSameArgumentsAndResetsOnProgress() {
        var tracker = ToolFailureTracker()
        let call = ToolCall(name: "computer", arguments: ["action": .string("key"), "key": .string("escape")])
        let other = ToolCall(name: "computer", arguments: ["key": .string("return"), "action": .string("key")])
        let error = ToolResult.fail("Focus changed")
        XCTAssertFalse(tracker.record(call, result: error))
        XCTAssertFalse(tracker.record(call, result: error))
        XCTAssertFalse(tracker.record(other, result: error))
        XCTAssertFalse(tracker.record(other, result: .ok("Done")))
        XCTAssertFalse(tracker.record(other, result: error))
        XCTAssertFalse(tracker.record(other, result: error))
        XCTAssertTrue(tracker.record(other, result: error))
        XCTAssertFalse(tracker.record(other, result: .fail("Different failure")))
    }

    func testWorkspaceAvailabilityTracksRemovalAndFileReplacement() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let folder = fixture.root.appendingPathComponent("workspace")
        XCTAssertFalse(WorkspacePath.isAvailable(folder))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertTrue(WorkspacePath.isAvailable(folder))
        try FileManager.default.removeItem(at: folder)
        try fixture.write("workspace", "file")
        XCTAssertFalse(WorkspacePath.isAvailable(folder))
    }

    func testDesktopApprovalRestoresOnlyTheOriginalProcessFromTalos() {
        let launchDate = Date(timeIntervalSince1970: 42)
        let focus = DesktopApprovalFocus(processID: 10, launchDate: launchDate)

        XCTAssertEqual(focus.decision(foreground: 10, talos: 20, targetLaunchDate: launchDate), .proceed)
        XCTAssertEqual(focus.decision(foreground: 20, talos: 20, targetLaunchDate: launchDate), .restore)
        XCTAssertEqual(focus.decision(foreground: 30, talos: 20, targetLaunchDate: launchDate), .refuse)
        XCTAssertEqual(focus.decision(foreground: nil, talos: 20, targetLaunchDate: launchDate), .refuse)
        XCTAssertEqual(focus.decision(foreground: 20, talos: 20, targetLaunchDate: nil), .refuse)
        XCTAssertEqual(focus.decision(foreground: 10, talos: 20, targetLaunchDate: launchDate + 1), .refuse)
    }

    func testBrowserPageTargetRejectsAnUnrelatedPage() throws {
        let expected = "https://example.com/forms?draft=37"
        XCTAssertTrue(BrowserController.matchesPage(expected, expected: expected))
        XCTAssertFalse(BrowserController.matchesPage("https://example.com/forms?draft=38", expected: expected))
        XCTAssertFalse(BrowserController.matchesPage("https://example.net/forms?draft=37", expected: expected))
        XCTAssertFalse(BrowserController.matchesPage(nil, expected: expected))
        XCTAssertFalse(BrowserController.matchesPage("forms", expected: "forms"))
        let workspace = try TestWorkspace()
        defer { workspace.remove() }
        try workspace.write("form.html", "<title>Local test</title>")
        let page = workspace.root.appendingPathComponent("form.html")
        let alias = workspace.root.appendingPathComponent("alias.html")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: page)
        XCTAssertTrue(BrowserController.matchesPage(page.absoluteString, expected: alias.absoluteString))
        XCTAssertFalse(BrowserController.matchesPage(page.absoluteString, expected: alias.absoluteString + "#other"))
    }

    private func runner(_ root: URL, readOnly: Bool = false) -> ToolRunner {
        var context = ToolContext(workspace: root.path, sandbox: .fullAccess, network: false,
            enabledShell: true, enabledFileEdits: true, enabledComputerUse: false,
            enabledWeb: false, enabledBrowser: false, enabledPlan: true, skills: [], mcpTools: [])
        context.readOnly = readOnly
        return ToolRunner(context: context)
    }
    func testGoalRequiresReadingEachWrittenFileOrRunningACheck() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let tool = runner(fixture.root)
        var checkpoint = RunCheckpoint()
        try fixture.write("other.txt", "unrelated")
        for (name, path) in [("write_file", "a.txt"), ("write_file", "b.txt"),
                             ("read_file", "other.txt"), ("read_file", "a.txt"), ("read_file", "./b.txt")] {
            let call = ToolCall(name: name, arguments: ["path": .string(path), "content": .string("fixture")])
            let result = await tool.run(call)
            XCTAssertEqual(result.status, .succeeded, result.output)
            checkpoint.record(call, status: result.status, workspace: fixture.root)
            XCTAssertEqual(checkpoint.verificationGap == nil, path == "./b.txt", path)
            checkpoint = try JSONDecoder().decode(RunCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        }
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(checkpoint), as: UTF8.self).contains("a.txt"))
    }

    func testPatchPreviewDistinguishesCodeFromFileHeaders() {
        let patch = """
        --- a/first
        +++ b/first
        @@ -1,2 +1,2 @@
         context with diff --git inside
        --- removed
        +++ added
        --- a/second
        +++ b/second
        @@ -1 +1 @@
        -before
        +after
        """
        let preview = PatchPreview.parse(patch)
        XCTAssertEqual(preview.files.map(\.path), ["first", "second"])
        XCTAssertEqual(preview.added, 2)
        XCTAssertEqual(preview.removed, 2)
    }

    func testUndoTracksPatchPayloadResemblingHeaders() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("query.sql", "-- removed\n")
        var context = runner(fixture.root).context
        context.trackFileWrites = true
        let patch = "--- a/query.sql\n+++ b/query.sql\n@@ -1 +1 @@\n--- removed\n+++ added\n"
        XCTAssertNil(EditHistory.prepare(patch: patch.replacingOccurrences(of: "a/query.sql", with: "a/other.sql"), in: fixture.root))
        let result = await ToolRunner(context: context).run(ToolCall(name: "apply_patch", arguments: ["patch": .string(patch)]))
        XCTAssertEqual(result.status, .succeeded, result.output)
        var history = EditHistory()
        history.record(result, turnID: UUID())
        XCTAssertEqual(history.latestPaths, ["query.sql"])
        try history.undo(in: fixture.root)
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("query.sql"), encoding: .utf8), "-- removed\n")
    }

    func testReadFileUsesPhysicalLinesAndRejectsInvalidRanges() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("file", "one\r\ntwo\r\n")
        let tool = runner(fixture.root)
        let read = await tool.run(ToolCall(name: "read_file", arguments: [
            "path": .string("file"), "start_line": .number(2)
        ]))
        XCTAssertTrue(read.output.hasSuffix("(2 lines)\n2| two"), read.output)
        let pastEnd = await tool.run(ToolCall(name: "read_file", arguments: [
            "path": .string("file"), "start_line": .number(3)
        ]))
        XCTAssertEqual(pastEnd.status, .failed)
    }

    func testReadFileBoundsOutputAndCanResumeDenseLineRanges() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("many", String(repeating: "\n", count: 100_000) + "😀\n")
        let tool = runner(fixture.root)
        let read = await tool.run(ToolCall(name: "read_file", arguments: [
            "path": .string("many"), "end_line": .number(100_001)
        ]))
        XCTAssertTrue(read.output.contains("100001 lines"))
        XCTAssertTrue(read.output.contains("Continue with start_line="))
        XCTAssertLessThan(read.output.utf8.count, 31_000)
        let last = await tool.run(ToolCall(name: "read_file", arguments: [
            "path": .string("many"), "start_line": .number(100_001)
        ]))
        XCTAssertTrue(last.output.hasSuffix("100001| 😀"))
    }

    func testListFilesPrunesAtDepthAndReportsMissingDirectories() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("src/deep/file", "content")
        try fixture.write(".build/ignore", "generated")
        let tool = runner(fixture.root)
        let listing = await tool.run(ToolCall(name: "list_files", arguments: ["depth": .number(1)]))
        XCTAssertEqual(listing.output, "src/")
        let missing = await tool.run(ToolCall(name: "list_files", arguments: ["path": .string("missing")]))
        XCTAssertEqual(missing.status, .failed)
    }

    func testReadFileResumesInsideUTF8LineWithoutSplittingScalars() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let line = String(repeating: "🫛", count: 10_000)
        try fixture.write("huge", "abc\r\n" + line + "\r\nlast")
        let tool = runner(fixture.root)
        func read(_ byte: Int) async -> ToolResult {
            await tool.run(ToolCall(name: "read_file", arguments: [
                "path": .string("huge"), "start_line": .number(2), "end_line": .number(2),
                "start_byte": .number(Double(byte))
            ]))
        }
        let first = await read(1)
        let head = try XCTUnwrap(first.output.components(separatedBy: "\n").dropFirst().first)
        let offset = 1 + head.dropFirst(3).utf8.count
        XCTAssertTrue(first.output.contains("start_byte=\(offset)."))
        let rest = await read(offset)
        let tail = try XCTUnwrap(rest.output.components(separatedBy: "\n").last)
        XCTAssertEqual(String(head.dropFirst(3)) + String(tail.dropFirst(3)), line)
        for byte in [-1, 0, 2, 40_001] {
            let invalid = await read(byte)
            XCTAssertEqual(invalid.status, .failed)
        }
    }

    func testGitDiscoveryRespectsNestedIgnoresAndTrackedExceptions() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        _ = try fixture.git(["init", "-b", "main"])
        try fixture.write(".gitignore", "generated/\n*.tmp\n")
        try fixture.write("src/.gitignore", "omit*\n!omit-keep.swift\n")
        for path in ["generated/temp.swift", "src/omit.swift", "src/omit-keep.swift", "src/file.tmp",
                     "src/active.swift", "src/tracked.tmp", "src/node_modules/vendor.swift"] {
            try fixture.write(path, "literal[ match\n")
        }
        _ = try fixture.git(["add", "-f", "src/tracked.tmp", "src/active.swift"])
        let tool = runner(fixture.root)
        let listing = await tool.run(ToolCall(name: "list_files", arguments: ["depth": .number(4)]))
        let results = await tool.run(ToolCall(name: "search_files", arguments: [
            "query": .string("LITERAL["), "literal": .bool(true), "ignore_case": .bool(true)
        ]))
        for result in [listing, results] {
            XCTAssertEqual(result.status, .succeeded, result.output)
            for name in ["src/active.swift", "src/omit-keep.swift", "src/tracked.tmp"] {
                XCTAssertTrue(result.output.contains(name), result.output)
            }
            for name in ["src/omit.swift", "file.tmp", "generated/", "node_modules/"] {
                XCTAssertFalse(result.output.contains(name), result.output)
            }
        }
        XCTAssertEqual(results.output.split(separator: "\n").count, 3)
        let scoped = await tool.run(ToolCall(name: "search_files", arguments: [
            "path": .string("src"), "query": .string("match"), "glob": .string("*.swift")
        ]))
        XCTAssertEqual(scoped.output.split(separator: "\n").count, 2, scoped.output)
        XCTAssertFalse(scoped.output.contains("tracked.tmp"))
        let limited = await tool.run(ToolCall(name: "list_files", arguments: ["limit": .number(1)]))
        XCTAssertTrue(limited.output.contains("truncated"))
    }

    func testSearchPrunesIgnoredDirectoriesAndKeepsMatchesMentioningThem() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("src/code.swift", "Needle[ /.git/\n")
        try fixture.write("src/other.txt", "Needle[\n")
        try fixture.write(".build/ignored.swift", "Needle[\n")
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("alias.swift"),
            withDestinationURL: fixture.root.appendingPathComponent(".build/ignored.swift"))
        let result = await runner(fixture.root).run(ToolCall(name: "search_files", arguments: [
            "query": .string("needle["), "literal": .bool(true), "ignore_case": .bool(true),
            "glob": .string("*.swift")
        ]))
        XCTAssertEqual(result.status, .succeeded, result.output)
        XCTAssertEqual(result.output.split(separator: "\n").count, 1, result.output)
        XCTAssertTrue(result.output.hasSuffix("src/code.swift:1:Needle[ /.git/"), result.output)
    }

    func testDirectFileReadersHonorSettingsAndDelegatedRoot() async throws {
        let project = try TestWorkspace(), outside = try TestWorkspace()
        defer { project.remove(); outside.remove() }
        try project.write("item", "secret")
        try outside.write("item", "secret")
        let alias = project.root.appendingPathComponent("other")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside.root)
        for enabled in [false, true] {
            let context = ToolContext(workspace: project.root.path, sandbox: .workspaceWrite, network: false,
                                      enabledShell: false, enabledFileEdits: enabled, enabledComputerUse: false,
                                      enabledWeb: false, enabledBrowser: false, enabledPlan: false,
                                      skills: [], mcpTools: [], workspaceOnly: enabled)
            let runner = ToolRunner(context: context)
            let prompt = ToolPrompt.system(context: context)
            for name in ["read_file", "list_files", "search_files", "view_image", "lsp", "search_codebase"] {
                let result = await runner.run(ToolCall(name: name, arguments: [
                    "path": .string(enabled ? "other/item" : "item"), "query": .string("secret")
                ]))
                XCTAssertEqual(result.status, .denied, name)
                XCTAssertFalse(result.output.contains("secret"))
                XCTAssertNil(result.attachmentPath)
                if !enabled { XCTAssertFalse(prompt.contains("- \(name):")) }
            }
        }
    }

    func testImageViewingRequiresValidMedia() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let tools = runner(fixture.root)
        try fixture.write("bad.png", "text")
        try fixture.write("bad.pdf", "text")
        for path in [".", "bad.png", "bad.pdf"] {
            let result = await tools.run(ToolCall(name: "view_image", arguments: ["path": .string(path)]))
            XCTAssertEqual(result.status, .failed, path)
            XCTAssertNil(result.attachmentPath)
        }
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try png.write(to: fixture.root.appendingPathComponent("image.png"))
        let valid = await tools.run(ToolCall(name: "view_image", arguments: ["path": .string("image.png")]))
        XCTAssertEqual(valid.status, .succeeded, valid.output)
        XCTAssertNotNil(valid.attachmentPath)
    }

    func testCreatingAFileCannotClobberAConcurrentWriter() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let relative = "created.txt"
        let url = fixture.root.appendingPathComponent(relative)
        let before = try XCTUnwrap(EditHistory.prepare(file: url, in: fixture.root)?.files[relative])
        try fixture.write(relative, "user content")
        let proposed = EditHistory.Snapshot(data: Data("model content".utf8), mode: 0o666)
        XCTAssertThrowsError(try proposed.restore(relative, in: fixture.root, replacing: before, creating: true))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "user content")
    }

    func testAtomicWriteDoesNotReplaceSymbolicLinks() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let alias = fixture.root.appendingPathComponent("alias")
        let target = fixture.root.appendingPathComponent("target")
        try FileManager.default.createSymbolicLink(atPath: alias.path, withDestinationPath: "target")
        for dangling in [true, false] {
            if !dangling { try fixture.write("target", "before") }
            let result = await runner(fixture.root).run(ToolCall(name: "write_file", arguments: [
                "path": .string("alias"), "content": .string("after")
            ]))
            XCTAssertEqual(result.status, .failed)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: alias.path), "target")
            XCTAssertEqual(FileManager.default.fileExists(atPath: target.path), !dangling)
        }
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "before")
    }

    func testUnchangedOrRevertedTurnKeepsPreviousUndo() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("original", "initial")
        try fixture.write("other", "before")
        var context = runner(fixture.root).context
        context.trackFileWrites = true
        let tools = ToolRunner(context: context)
        var history = EditHistory()
        let turn = UUID()
        for (path, content, id) in [("original", "changed", UUID()), ("other", "before", UUID()),
                                    ("other", "after", turn), ("other", "before", turn)] {
            let result = await tools.run(ToolCall(name: "write_file", arguments: [
                "path": .string(path), "content": .string(content)
            ]))
            XCTAssertEqual(result.status, .succeeded, result.output)
            history.record(result, turnID: id)
        }
        XCTAssertEqual(history.latestPaths, ["original"])
        try fixture.write("other", "user edit")
        try history.undo(in: fixture.root)
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("original"), encoding: .utf8), "initial")
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("other"), encoding: .utf8), "user edit")
    }

    func testRealToolReadWritePatchAndExecute() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        _ = try fixture.git(["init", "-b", "main"])
        let tools = runner(fixture.root)
        let write = await tools.run(ToolCall(name: "write_file", arguments: ["path": .string("answer.txt"), "content": .string("42\n")]))
        XCTAssertEqual(write.status, .succeeded, write.output)
        let patch = "--- a/answer.txt\n+++ b/answer.txt\n@@ -1 +1 @@\n-42\n+49\n"
        let edit = await tools.run(ToolCall(name: "apply_patch", arguments: ["patch": .string(patch)]))
        XCTAssertEqual(edit.status, .succeeded, edit.output)
        let read = await tools.run(ToolCall(name: "read_file", arguments: ["path": .string("answer.txt")]))
        XCTAssertTrue(read.output.contains("49"), read.output)
        let shell = await tools.run(ToolCall(name: "shell", arguments: ["command": .string("test \"$(cat answer.txt)\" = 49 && printf verified")]))
        XCTAssertEqual(shell.status, .succeeded, shell.output)
        XCTAssertTrue(shell.output.contains("verified"))
    }
    func testTurnHistoryCombinesWritesAndPatchesAcrossRestart() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        _ = try fixture.git(["init", "-b", "main"])
        try fixture.write("one", "original\n")
        try fixture.write("two", "second\n")
        var context = runner(fixture.root).context
        context.trackFileWrites = true
        let tool = ToolRunner(context: context)
        var history = EditHistory()
        let turn = UUID()
        let patch = """
        --- a/one
        +++ b/one
        @@ -1 +1 @@
        -written
        +patched
        --- a/two
        +++ b/two
        @@ -1 +1 @@
        -second
        +updated
        """
        for call in [
            ToolCall(name: "write_file", arguments: ["path": .string("one"), "content": .string("written\n")]),
            ToolCall(name: "apply_patch", arguments: ["patch": .string(patch)]),
            ToolCall(name: "write_file", arguments: ["path": .string("new"), "content": .string("new")])
        ] {
            let result = await tool.run(call)
            XCTAssertEqual(result.status, .succeeded, result.output)
            history.record(result, turnID: turn)
        }
        XCTAssertEqual(history.latestPaths, ["new", "one", "two"])
        history = try JSONDecoder().decode(EditHistory.self, from: JSONEncoder().encode(history))
        func text(_ path: String) throws -> String {
            try String(contentsOf: fixture.root.appendingPathComponent(path), encoding: .utf8)
        }
        let next = await tool.run(ToolCall(name: "write_file", arguments: [
            "path": .string("one"), "content": .string("later")
        ]))
        history.record(next, turnID: UUID())
        XCTAssertEqual(history.latestPaths, ["one"])
        try history.undo(in: fixture.root)
        XCTAssertEqual(try text("one"), "patched\n")
        try fixture.write("two", "manual")
        XCTAssertThrowsError(try history.undo(in: fixture.root))
        XCTAssertEqual(try text("new"), "new")
        XCTAssertEqual(try text("one"), "patched\n")
        XCTAssertEqual(try text("two"), "manual")
        try fixture.write("two", "updated\n")
        try history.undo(in: fixture.root)
        XCTAssertEqual(try text("one"), "original\n")
        XCTAssertEqual(try text("two"), "second\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("new").path))
        XCTAssertTrue(history.latestPaths.isEmpty)
    }

    func testTurnHistoryRejectsWorkspaceSwitchSymlinkAndUntrackedChanges() async throws {
        let fixture = try TestWorkspace()
        let other = try TestWorkspace()
        defer { fixture.remove(); other.remove() }
        try fixture.write("folder/file", "initial")
        try other.write("folder/file", "after")
        var context = runner(fixture.root).context
        context.trackFileWrites = true
        let result = await ToolRunner(context: context).run(ToolCall(name: "write_file", arguments: [
            "path": .string("folder/file"), "content": .string("after")
        ]))
        var history = EditHistory()
        let turn = UUID()
        history.record(result, turnID: turn)
        XCTAssertEqual(history.latestPaths, ["folder/file"])
        XCTAssertThrowsError(try history.undo(in: other.root))
        let folder = fixture.root.appendingPathComponent("folder")
        try FileManager.default.moveItem(at: folder, to: fixture.root.appendingPathComponent("saved"))
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other.root.appendingPathComponent("folder"))
        XCTAssertThrowsError(try history.undo(in: fixture.root))
        XCTAssertEqual(try String(contentsOf: other.root.appendingPathComponent("folder/file"), encoding: .utf8), "after")
        history.record(.ok("Untracked edit"), turnID: turn)
        history.record(result, turnID: turn)
        XCTAssertTrue(history.latestPaths.isEmpty)
    }

    func testMultiTurnUndoValidatesEverySnapshotAndRestoresOnlyRequestedTurns() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        var context = runner(fixture.root).context
        context.trackFileWrites = true
        let tool = ToolRunner(context: context)
        var history = EditHistory()
        let source = fixture.root.appendingPathComponent("script")
        try fixture.write("script", "original")
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: source.path)
        func write(_ name: String, _ content: String, _ turn: UUID) async {
            let result = await tool.run(ToolCall(name: "write_file", arguments: [
                "path": .string(name), "content": .string(content)
            ]))
            XCTAssertEqual(result.status, .succeeded, result.output)
            history.record(result, turnID: turn)
        }
        await write("earlier", "keep", UUID())
        let turn = UUID()
        await write("script", "one", turn)
        await write("new", "created", turn)
        await write("script", "two", UUID())
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: source.path))
        let newFile = fixture.root.appendingPathComponent("new")
        history = try JSONDecoder().decode(EditHistory.self, from: JSONEncoder().encode(history))
        XCTAssertEqual(try history.previewUndo(turns: 2), ["new", "script"])
        for n in [-1, 0, 4, Int.max] {
            XCTAssertThrowsError(try history.previewUndo(turns: n))
            XCTAssertThrowsError(try history.undo(in: fixture.root, turns: n))
        }
        try fixture.write("new", "user change")
        XCTAssertThrowsError(try history.undo(in: fixture.root, turns: 2))
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "two")
        try fixture.write("new", "created")
        try history.undo(in: fixture.root, turns: 2)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "original")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: source.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: newFile.path))
        XCTAssertEqual(history.latestPaths, ["earlier"])

        await write("script", "agent", UUID())
        try fixture.write("script", "intervening")
        await write("script", "second agent", UUID())
        XCTAssertThrowsError(try history.previewUndo(turns: 2))
        XCTAssertThrowsError(try history.undo(in: fixture.root, turns: 2))
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "second agent")
        try history.undo(in: fixture.root)
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "intervening")
    }

    func testTurnHistoryRestoresDeletedExecutableAndRejectsCaseAliases() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        _ = try fixture.git(["init", "-b", "main"])
        try fixture.write("scripts/task", "run\n")
        let script = fixture.root.appendingPathComponent("scripts/task")
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: script.path)
        var context = runner(fixture.root).context
        context.trackFileWrites = true
        let tool = ToolRunner(context: context)
        let patch = "--- a/scripts/task\n+++ /dev/null\n@@ -1 +0,0 @@\n-run\n"
        let result = await tool.run(ToolCall(name: "apply_patch", arguments: ["patch": .string(patch)]))
        XCTAssertEqual(result.status, .succeeded, result.output)
        var history = EditHistory()
        history.record(result, turnID: UUID())
        XCTAssertEqual(history.latestPaths, ["scripts/task"])
        try history.undo(in: fixture.root)
        XCTAssertEqual(try String(contentsOf: script, encoding: .utf8), "run\n")
        let attributes = try FileManager.default.attributesOfItem(atPath: script.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o750)

        let turn = UUID()
        for name in ["alias", "ALIAS"] {
            let write = await tool.run(ToolCall(name: "write_file", arguments: [
                "path": .string(name), "content": .string(name)
            ]))
            history.record(write, turnID: turn)
        }
        XCTAssertTrue(history.latestPaths.isEmpty)
    }

    func testWriteCheckpointRoundTripsAndProtectsForeignChanges() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let file = fixture.root.appendingPathComponent("answer.txt")
        try Data("original".utf8).write(to: file)
        var context = runner(fixture.root).context
        context.trackFileWrites = true
        let result = await ToolRunner(context: context).run(
            ToolCall(name: "write_file", arguments: ["path": .string("answer.txt"), "content": .string("agent")])
        )
        let captured = try XCTUnwrap(result.fileWriteCheckpoint)
        let checkpoint = try JSONDecoder().decode(FileWriteCheckpoint.self, from: JSONEncoder().encode(captured))
        try Data("user".utf8).write(to: file)
        XCTAssertThrowsError(try checkpoint.restore(in: fixture.root))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "user")
        try Data("agent".utf8).write(to: file)
        try checkpoint.restore(in: fixture.root)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")

        let newFile = fixture.root.appendingPathComponent("new.txt")
        let newCheckpoint = try XCTUnwrap(FileWriteCheckpoint.capture(file: newFile, root: fixture.root, written: Data("new".utf8)))
        XCTAssertNil(newCheckpoint.before)
    }

    func testNestedWorkspacePatchMatchesPreviewAndUndo() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        _ = try fixture.git(["init", "-b", "main"])
        let folder = fixture.root.appendingPathComponent("src")
        let paths = ["sample.txt", "src/sample.txt", "src/src/sample.txt"]
        for path in paths { try fixture.write(path, "base\n") }
        func contents() throws -> [String] {
            try paths.map { try String(contentsOf: fixture.root.appendingPathComponent($0), encoding: .utf8) }
        }
        var context = ToolContext(workspace: folder.path, sandbox: .workspaceWrite, network: false,
            enabledShell: false, enabledFileEdits: true, enabledComputerUse: false, enabledWeb: false,
            enabledBrowser: false, enabledPlan: true, skills: [], mcpTools: [])
        context.trackFileWrites = true
        let runner = ToolRunner(context: context)
        let patch = "--- a/src/sample.txt\n+++ b/src/sample.txt\n@@ -1 +1 @@\n-base\n+changed\n"
        let call = ToolCall(name: "apply_patch", arguments: ["patch": .string(patch)])
        let result = await runner.run(call)
        XCTAssertEqual(result.status, .succeeded, result.output)
        XCTAssertEqual(try contents(), ["base\n", "base\n", "changed\n"])
        var history = EditHistory()
        history.record(result, turnID: UUID())
        XCTAssertEqual(history.latestPaths, ["src/sample.txt"])
        try history.undo(in: folder)
        XCTAssertEqual(try contents(), Array(repeating: "base\n", count: 3))
        let reapplied = await runner.run(call)
        let reversed = await runner.undoPatch(try XCTUnwrap(reapplied.patchCheckpoint))
        XCTAssertEqual(reversed.status, .succeeded, reversed.output)
        XCTAssertEqual(try contents(), Array(repeating: "base\n", count: 3))
    }

    func testBackgroundGitStatusDoesNotRefreshIndexOnDisk() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        _ = try fixture.git(["init", "-b", "main"])
        try fixture.write("file", "staged\n")
        _ = try fixture.git(["add", "--", "file"])
        let index = fixture.root.appendingPathComponent(".git/index")
        let before = try Data(contentsOf: index)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)],
                                             ofItemAtPath: fixture.root.appendingPathComponent("file").path)
        let status = await GitService.status(in: fixture.root)
        XCTAssertEqual(status.files.map(\.path), ["file"])
        XCTAssertTrue(status.files.first?.staged == true)
        XCTAssertEqual(try Data(contentsOf: index), before)
    }

    func testPatchUndoPersistsAndRejectsConflictingEdits() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        _ = try fixture.git(["init", "-b", "main"])
        try fixture.write("one.txt", "first\n")
        try fixture.write("two.txt", "second\n")
        var context = runner(fixture.root).context
        context.trackFileWrites = true
        let tool = ToolRunner(context: context)
        let patch = """
        --- a/one.txt
        +++ b/one.txt
        @@ -1 +1 @@
        -first
        +updated one
        --- a/two.txt
        +++ b/two.txt
        @@ -1 +1 @@
        -second
        +updated two
        """
        let applied = await tool.run(ToolCall(name: "apply_patch", arguments: ["patch": .string(patch)]))
        let checkpoint = try XCTUnwrap(applied.patchCheckpoint, applied.output)
        var session = Session(title: "Patch")
        session.patchCheckpoint = checkpoint
        let reloaded = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        let undo = try XCTUnwrap(reloaded.patchCheckpoint)
        try fixture.write("two.txt", "manual edit\n")
        let conflicting = await tool.undoPatch(undo)
        XCTAssertEqual(conflicting.status, .failed)
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("one.txt"), encoding: .utf8), "updated one\n")
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("two.txt"), encoding: .utf8), "manual edit\n")
        try fixture.write("two.txt", "updated two\n")
        let restored = await tool.undoPatch(undo)
        XCTAssertEqual(restored.status, .succeeded, restored.output)
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("one.txt"), encoding: .utf8), "first\n")
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("two.txt"), encoding: .utf8), "second\n")
    }

    func testWorktreeFileToolsRejectAnAbsolutePathInAnotherWorktree() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let child = try TestWorkspace(root: fixture.root.appendingPathComponent("worktree"))
        let outsideFile = fixture.root.appendingPathComponent("parent.txt")
        var context = runner(child.root).context
        context.workspaceOnly = true
        let result = await ToolRunner(context: context).run(
            ToolCall(name: "write_file", arguments: ["path": .string(outsideFile.path), "content": .string("wrong")])
        )
        XCTAssertEqual(result.status, .failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideFile.path))
    }

    func testLanguageServerEditAliasesRequireApproval() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        for action in ["apply", "APPLY", "apply_code_action", "Apply_Code_Action", "Format"] {
            let call = ToolCall(name: "lsp", arguments: ["action": .string(action)])
            XCTAssertTrue(ToolRunner.requiresApproval(call), action)
            let result = await runner(fixture.root, readOnly: true).run(call)
            XCTAssertEqual(result.status, .denied, action)
        }
        XCTAssertFalse(ToolRunner.requiresApproval(ToolCall(name: "lsp", arguments: ["action": .string("diagnostics")])))
    }

    func testReadOnlyAndPluginMutationsRequireApproval() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        for name in ["shell", "terminal", "write_file", "create_document", "apply_patch", "mcp__fixture__write"] {
            let call = ToolCall(name: name, arguments: [:])
            XCTAssertTrue(ToolRunner.requiresApproval(call), name)
            let result = await runner(fixture.root, readOnly: true).run(call)
            XCTAssertEqual(result.status, .denied, name)
        }
    }
    func testShellCancellationAndTimeoutAreBounded() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let tools = runner(fixture.root)
        let start = Date()
        let pending = Task { await tools.run(ToolCall(name: "shell", arguments: ["command": .string("exec /bin/sleep 20")])) }
        try await Task.sleep(nanoseconds: 150_000_000)
        pending.cancel()
        let result = await pending.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertEqual(result.status, .failed)
        XCTAssertTrue(result.output.contains("Cancelled"))
        let timeoutStart = Date()
        let timed = await tools.run(ToolCall(name: "shell", arguments: ["command": .string("exec /bin/sleep 20"), "timeout_seconds": .number(1)]))
        XCTAssertEqual(timed.status, .failed)
        XCTAssertTrue(timed.output.contains("timed out"))
        XCTAssertLessThan(Date().timeIntervalSince(timeoutStart), 3)
    }
    func testTerminalCannotReuseShellAfterReplacingWorkspaceAtSamePath() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let directory = fixture.root.appendingPathComponent("working", isDirectory: true)
        let old = fixture.root.appendingPathComponent("previous", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let manager = TerminalManager()
        do {
            let original = try await manager.session(for: directory.path)
            _ = try await original.run("export TALOS_WORKSPACE_MARKER=original", timeout: 3)
            try FileManager.default.moveItem(at: directory, to: old)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let fresh = try await manager.session(for: directory.path)
            XCTAssertFalse(fresh === original)
            let result = try await fresh.run("printf '%s' ${TALOS_WORKSPACE_MARKER:-fresh}", timeout: 3)
            XCTAssertEqual(result.output, "fresh")
            try FileManager.default.moveItem(at: directory, to: fixture.root.appendingPathComponent("moved"))
            try FileManager.default.moveItem(at: old, to: directory)
            do {
                _ = try await fresh.run("printf stale", timeout: 2)
                XCTFail("A stale shell accepted a command")
            } catch is TerminalError {}
            let closed = await fresh.isClosed
            XCTAssertTrue(closed)
            await manager.closeAll()
        } catch { await manager.closeAll(); throw error }
    }

    func testCancelledTerminalRequestNeverDispatchesAndLeavesIdleShellUsable() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let session = TerminalSession(workspace: fixture.root)
        do {
            try await session.start()
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await session.run("echo unexpected > cancelled", timeout: 2)
            }
            do {
                _ = try await cancelled.value
                XCTFail("Cancelled terminal request was sent")
            } catch is CancellationError {}
            let result = try await session.run("printf ready", timeout: 2)
            XCTAssertEqual(result.output, "ready")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("cancelled").path))
            await session.close()
        } catch { await session.close(); throw error }
    }

    func testPersistentTerminalRetainsStateAndRejectsOverlappingCommands() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let session = TerminalSession(workspace: fixture.root)
        do {
            try await session.start()
            let initial = try await session.run("export TALOS_FIXTURE_VALUE=42", timeout: 3)
            XCTAssertEqual(initial.exitCode, 0)
            let value = try await session.run("printf '%s' $TALOS_FIXTURE_VALUE", timeout: 3)
            XCTAssertEqual(value.output, "42")
            let slow = try await session.run("sleep 1; printf done", timeout: 0.1)
            XCTAssertTrue(slow.timedOut)
            do { _ = try await session.run("printf overlap", timeout: 1); XCTFail("Must not overlap") }
            catch { XCTAssertTrue(error.localizedDescription.contains("already running")) }
            // Process scheduling and delivery of the completion marker can
            // lag separately, especially on a busy CI worker.
            let deadline = ContinuousClock.now + .seconds(8)
            var output = ""
            while ContinuousClock.now < deadline {
                output = await session.read()
                if output.contains("done") { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(output.contains("done"), output)
            while true {
                do {
                    let next = try await session.run("printf ready", timeout: 2)
                    XCTAssertEqual(next.output, "ready")
                    break
                } catch where error.localizedDescription.contains("already running") && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(25))
                }
            }
            await session.close()
        } catch { await session.close(); throw error }
    }

    func testInteractiveTerminalInputCannotConsumeCompletionMarker() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let session = TerminalSession(workspace: fixture.root)
        do {
            try await session.start()
            let waiting = try await session.run("read -r reply; printf 'input: %s' \"$reply\"", timeout: 0.2)
            XCTAssertTrue(waiting.timedOut)
            try await session.send("received")
            var output = ""
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(50))
                output = await session.read()
                if output.contains("input: received") { break }
            }
            XCTAssertTrue(output.contains("input: received"), output)
            let result = try await session.run("false", timeout: 3)
            XCTAssertEqual(result.exitCode, 1)
            await session.close()
        } catch { await session.close(); throw error }
    }

    func testTerminalPreservesLongQuotedCommandsAndSplitUTF8Output() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let session = TerminalSession(workspace: fixture.root)
        do {
            try await session.start()
            let payload = String(repeating: "😀'α", count: 1200)
            let long = try await session.run("printf '%s' \"\(payload)\"", timeout: 4)
            XCTAssertEqual(long.exitCode, 0)
            XCTAssertEqual(long.output, payload)
            let split = try await session.run(#"printf '\360\237'; /bin/sleep 0.2; printf '\245\225'"#, timeout: 3)
            XCTAssertEqual(split.exitCode, 0)
            XCTAssertEqual(split.output, "🥕")
            await session.close()
        } catch { await session.close(); throw error }
    }

    func testTerminalPollingDoesNotStealAnActiveCommandsExitStatus() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let session = TerminalSession(workspace: fixture.root)
        do {
            try await session.start()
            let running = Task {
                try await session.run("/bin/sleep 0.15; printf complete; false", timeout: 3)
            }
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(10))
                if await session.read().contains("complete") { break }
            }
            let result = try await running.value
            XCTAssertEqual(result.exitCode, 1)
            XCTAssertEqual(result.output, "complete")
            await session.close()
        } catch { await session.close(); throw error }
    }

    func testTerminalInterruptAfterTimeoutKeepsSessionUsable() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let session = TerminalSession(workspace: fixture.root)
        do {
            try await session.start()
            let waiting = try await session.run("export TALOS_STATE=ready; /bin/sleep 6", timeout: 0.2)
            XCTAssertTrue(waiting.timedOut)
            try await session.interrupt()
            var next: TerminalResult?
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(50))
                do {
                    next = try await session.run("printf '%s' $TALOS_STATE", timeout: 2)
                    break
                } catch let error as TerminalError where error.localizedDescription.contains("already running") {
                    continue
                }
            }
            XCTAssertEqual(next?.exitCode, 0)
            XCTAssertEqual(next?.output, "ready")
            await session.close()
        } catch { await session.close(); throw error }
    }

    func testRealSwiftLanguageServerReportsAndClearsDiagnostics() async throws {
        guard LSPManager.executable(named: "sourcekit-lsp") != nil else {
            throw XCTSkip("sourcekit-lsp is not installed")
        }
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let path = fixture.root.appendingPathComponent("main.swift").path
        try fixture.write("main.swift", "let answer: Int = \"wrong\"\n")
        do {
            let errors = try await LSPManager.shared.diagnostics(path: path)
            XCTAssertTrue(errors.contains(where: { $0.severity == 1 }), "Expected an actual type error")
            try fixture.write("main.swift", "let answer: Int = 42\n")
            let clean = try await LSPManager.shared.diagnostics(path: path)
            XCTAssertFalse(clean.contains(where: { $0.severity == 1 }), clean.map(\.message).joined(separator: "\n"))
            let symbols = try await LSPManager.shared.symbols(path: path)
            XCTAssertTrue(symbols.contains(where: { $0.name == "answer" }))
            await LSPManager.shared.stopAll()
        } catch {
            await LSPManager.shared.stopAll()
            if error.localizedDescription.contains("SOURCEKITD FATAL ERROR: Service is invalid") {
                throw XCTSkip("The host sandbox cannot connect to the SourceKit service: " + error.localizedDescription)
            }
            throw error
        }
    }

    func testRealClangLanguageServerReportsAndClearsDiagnostics() async throws {
        guard LSPManager.executable(named: "clangd") != nil else {
            throw XCTSkip("clangd is not installed")
        }
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let path = fixture.root.appendingPathComponent("main.c").path
        try fixture.write("main.c", "int answer = ;\n")
        do {
            let errors = try await LSPManager.shared.diagnostics(path: path)
            XCTAssertTrue(errors.contains(where: { $0.severity == 1 }), "Expected an actual type error")
            try fixture.write("main.c", "int answer = 42;\n")
            let clean = try await LSPManager.shared.diagnostics(path: path)
            XCTAssertFalse(clean.contains(where: { $0.severity == 1 }), clean.map(\.message).joined(separator: "\n"))
            let symbols = try await LSPManager.shared.symbols(path: path)
            XCTAssertTrue(symbols.contains(where: { $0.name == "answer" }))
            await LSPManager.shared.stopAll()
        } catch {
            await LSPManager.shared.stopAll()
            if error.localizedDescription.contains("SOURCEKITD FATAL ERROR: Service is invalid") {
                throw XCTSkip("The host sandbox cannot connect to the SourceKit service: " + error.localizedDescription)
            }
            throw error
        }
    }

    func testPatchCannotFollowSymlinkOutsideWorkspace() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let project = try TestWorkspace(root: fixture.root.appendingPathComponent("project"))
        let outside = try TestWorkspace(root: fixture.root.appendingPathComponent("outside"))
        try outside.write("answer.txt", "42\n")
        try FileManager.default.createSymbolicLink(at: project.root.appendingPathComponent("link"), withDestinationURL: outside.root)
        let result = await runner(project.root).run(ToolCall(name: "apply_patch", arguments: ["patch": .string("--- a/link/answer.txt\n+++ b/link/answer.txt\n@@ -1 +1 @@\n-42\n+49\n")]))
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(try String(contentsOf: outside.root.appendingPathComponent("answer.txt")), "42\n")
    }

    func testShellDrainsAndBoundsLargeOutput() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let result = await runner(fixture.root).run(ToolCall(name: "shell", arguments: ["command": .string("/usr/bin/yes x | /usr/bin/head -c 300000")]))
        XCTAssertEqual(result.status, .succeeded, result.output)
        XCTAssertTrue(result.output.contains("output truncated"))
        XCTAssertLessThan(result.output.count, 31_000)
    }
}

extension ToolExecutionTests {
    func testTerminalPolicyChangesDiscardOldShellAndEnforceReadOnly() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        func tool(_ mode: SandboxMode, network: Bool = false) -> ToolRunner {
            ToolRunner(context: ToolContext(workspace: fixture.root.path, sandbox: mode, network: network,
                enabledShell: true, enabledFileEdits: true, enabledComputerUse: false,
                enabledWeb: false, enabledBrowser: false, enabledPlan: false, skills: [], mcpTools: []))
        }
        func command(_ text: String, name: String = "terminal") -> ToolCall {
            ToolCall(name: name, arguments: ["command": .string(text), "timeout_seconds": .number(4)])
        }
        let initial = await tool(.workspaceWrite).run(command("export TALOS_POLICY=old; printf ok > allowed.txt"))
        XCTAssertEqual(initial.status, .succeeded, initial.output)
        let restricted = tool(.readOnly)
        let result = await restricted.run(command("printf '%s' \"${TALOS_POLICY:-fresh}\""))
        XCTAssertEqual(result.status, .succeeded, result.output)
        XCTAssertTrue(result.output.contains("fresh"), result.output)
        for name in ["terminal", "shell"] {
            let denied = await restricted.run(command("printf denied > blocked.txt", name: name))
            XCTAssertEqual(denied.status, .failed, denied.output)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("blocked.txt").path))
        }
        await TerminalManager.shared.close(for: fixture.root.path)
        XCTAssertFalse(ToolPrompt.system(context: restricted.context).contains("- write_file:"))
        XCTAssertTrue(try XCTUnwrap(tool(.fullAccess).sandboxProfile()).contains("(deny network*)"))
        XCTAssertNil(tool(.fullAccess, network: true).sandboxProfile())
    }
}
