import XCTest
import TalosToolParser

final class ProjectAndTitleTests: XCTestCase {
    func testInstructionPrecedenceAndBoundedContent() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        for name in [".claude/CLAUDE.md", "CLAUDE.md", ".talos/AGENTS.md", "AGENTS.md", "AGENTS.override.md"] {
            try fixture.write(name, "use " + name)
            XCTAssertEqual(ProjectInstructions.source(in: fixture.root)?.path, fixture.root.appendingPathComponent(name).path)
            XCTAssertTrue(ProjectInstructions.load(in: fixture.root)?.hasSuffix("use " + name) == true)
        }
        try fixture.write("AGENTS.override.md", " \n")
        XCTAssertTrue(ProjectInstructions.load(in: fixture.root)?.hasSuffix("use AGENTS.md") == true)
        try fixture.write("AGENTS.md", "x" + String(repeating: "🙂", count: 35_000) + "excluded")
        let clipped = try XCTUnwrap(ProjectInstructions.load(in: fixture.root))
        XCTAssertTrue(clipped.hasSuffix("\n…"))
        XCTAssertFalse(clipped.contains("excluded"))
    }

    func testInstructionFilesRejectSymlinksAndDirectories() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("outside/AGENTS.md", "outside")
        try fixture.write("project/CLAUDE.md", "inside")
        try fixture.write("project/AGENTS.override.md/nested", "directory")
        let project = fixture.root.appendingPathComponent("project")
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("AGENTS.md"),
            withDestinationURL: fixture.root.appendingPathComponent("outside/AGENTS.md"))
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent(".talos"),
            withDestinationURL: fixture.root.appendingPathComponent("outside"))
        XCTAssertTrue(ProjectInstructions.load(in: project)?.hasSuffix("inside") == true)
        XCTAssertEqual(ProjectInstructions.nested(in: fixture.root.appendingPathComponent("outside"), workspace: project), "")
    }

    func testReadAndListIncludeOnlyApplicableNestedInstructions() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("AGENTS.md", "root guide")
        try fixture.write("src/AGENTS.md", "source guide")
        try fixture.write("src/lib/CLAUDE.md", "library guide")
        try fixture.write("src/lib/file", "content")
        try fixture.write("src/other/AGENTS.md", "other guide")
        let context = ToolContext(workspace: fixture.root.path, sandbox: .readOnly, network: false,
            enabledShell: false, enabledFileEdits: true, enabledComputerUse: false,
            enabledWeb: false, enabledBrowser: false, enabledPlan: false, skills: [], mcpTools: [])
        for (name, path) in [("read_file", "src/lib/file"), ("list_files", "src/lib")] {
            let result = await ToolRunner(context: context).run(ToolCall(name: name, arguments: ["path": .string(path)]))
            let parent = try XCTUnwrap(result.output.range(of: "source guide"))
            let child = try XCTUnwrap(result.output.range(of: "library guide"))
            XCTAssertLessThan(parent.lowerBound, child.lowerBound)
            XCTAssertFalse(result.output.contains("root guide"))
            XCTAssertFalse(result.output.contains("other guide"))
        }
    }

    func testLegacyChatsKeepTheirNamesAndGainSafeDefaults() throws {
        let data = Data(#"{"title":"My custom title","projectPath":"/tmp/project"}"#.utf8)
        let session = try JSONDecoder().decode(Session.self, from: data)
        XCTAssertEqual(session.title, "My custom title")
        XCTAssertEqual(session.titleSource, .custom)
        XCTAssertFalse(session.isPinned)
        XCTAssertFalse(session.chatOnly)
    }

    func testChatModeAndToolActivitySurviveRestart() throws {
        var session = Session(title: "Test")
        session.chatOnly = true
        session.messages.append(ChatMessage(role: .tool, text: "ok", toolName: "computer", toolActivity: "key"))
        let data = try JSONEncoder().encode(session)
        let restored = try JSONDecoder().decode(Session.self, from: data)
        XCTAssertTrue(restored.chatOnly)
        XCTAssertEqual(restored.messages.first?.toolActivity, "key")
    }

    func testPinAndGeneratedTitleSurviveRestart() throws {
        var session = Session(title: "Improve navigation", titleSource: .generated, isPinned: true, projectPath: "/tmp/p")
        session.messages = [ChatMessage(role: .user, text: "Improve navigation")]
        let restored = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(restored, session)
    }

    func testPromptTitleUsesWholeWordsWithoutNewlines() {
        XCTAssertEqual(ChatTitle.fallback(for: "\nPlease fix the broken project navigation\nand update tests"), "fix the broken project navigation")
        XCTAssertLessThanOrEqual(ChatTitle.fallback(for: String(repeating: "👩🏽‍💻", count: 100)).count, 60)
        XCTAssertFalse(ChatTitle.fallback(for: String(repeating: "A long description ", count: 30)).hasSuffix(" "))
    }

    func testGeneratedTitlesRejectReasoningAndExplanations() {
        XCTAssertEqual(ChatTitle.generated("Title: “Fix project navigation”"), "Fix project navigation")
        XCTAssertNil(ChatTitle.generated("<think>reasoning</think> A title"))
        XCTAssertNil(ChatTitle.generated("Project navigation\nThis is a title because…"))
        XCTAssertNil(ChatTitle.generated("```swift\nprint(1)\n```"))
        XCTAssertNil(ChatTitle.generated("   "))
        XCTAssertNil(ChatTitle.generated("Title: “Invalid operation.”"))
        XCTAssertNil(ChatTitle.generated("Opération non valide"))
        XCTAssertEqual(ChatTitle.generated("Debug invalid operation errors"), "Debug invalid operation errors")
    }

    func testAutomaticTitlesOnlyAllowLoopbackOllama() {
        for value in ["http://localhost:11434", "https://127.0.0.1:11434", "http://[::1]:11434"] {
            XCTAssertTrue(ChatTitle.isLoopback(URL(string: value)!))
        }
        for value in ["https://provider.example", "http://192.168.1.4:11434", "http://localhost.evil.example", "file:///tmp", "http://key@localhost"] {
            XCTAssertFalse(ChatTitle.isLoopback(URL(string: value)!))
        }
    }

    func testLateTitleCannotOverwriteManualRenameOrNewerTitle() {
        var session = Session(title: "Prompt title", titleSource: .prompt)
        let activity = session.updatedAt
        XCTAssertFalse(session.applyGeneratedTitle("Stale result", replacing: "An older prompt"))
        XCTAssertTrue(session.applyGeneratedTitle("Project navigation", replacing: "Prompt title"))
        XCTAssertEqual(session.updatedAt, activity)
        session.titleSource = .custom
        XCTAssertFalse(session.applyGeneratedTitle("Overwrite", replacing: "Project navigation"))
        XCTAssertEqual(session.title, "Project navigation")
    }

    func testMovingChatPreservesMessagesAndInvalidatesWorkspaceApprovals() {
        var session = Session(title: "My chat", isPinned: true, projectPath: "/tmp/a",
                              messages: [ChatMessage(role: .user, text: "Question")], approvedTools: ["shell"])
        let messages = session.messages
        session.move(toProjectPath: "/tmp/b")
        XCTAssertEqual(session.projectPath, "/tmp/b")
        XCTAssertTrue(session.approvedTools.isEmpty)
        XCTAssertEqual(session.messages, messages)
        XCTAssertTrue(session.isPinned)
        XCTAssertEqual(session.title, "My chat")
    }

    @MainActor
    func testProjectsPersistRenameAndKeepFolderIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("projects.json")
        let store = ProjectStore(storageURL: url)
        let first = store.open(path: "/tmp/one/shared")
        let second = store.open(path: "/tmp/two/shared")
        XCTAssertNotEqual(first.id, second.id)
        store.rename(first, to: "Client application")
        let restored = ProjectStore(storageURL: url)
        XCTAssertEqual(restored.projects.first(where: { $0.id == first.id })?.name, "Client application")
        XCTAssertEqual(restored.open(path: first.path).id, first.id)
        XCTAssertEqual(restored.projects.count, 2)
        restored.rename(first, to: " \n ")
        XCTAssertEqual(restored.projects.first(where: { $0.id == first.id })?.name, "Client application")
    }
}
