import XCTest
import TalosToolParser

final class ProjectAndTitleTests: XCTestCase {
    func testPreviewDistinguishesEmptyFilesFromMissingOrOutsideFiles() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let root = fixture.root.appendingPathComponent("inside")
        let file = root.appendingPathComponent("preview.txt")
        try fixture.write("inside/preview.txt", "")
        guard case .text("") = ProjectPreview.load(file, root: root) else { return XCTFail("Empty file unavailable") }
        try fixture.write("inside/preview.txt", "sample")
        guard case .text("sample") = ProjectPreview.load(file, root: root) else { return XCTFail("Text missing") }
        try fixture.write("outside.txt", "private")
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"),
                                                  withDestinationURL: fixture.root.appendingPathComponent("outside.txt"))
        for path in ["link", "../outside.txt", "missing"] {
            guard case .unavailable = ProjectPreview.load(root.appendingPathComponent(path), root: root) else {
                return XCTFail("Unexpected preview for \(path)")
            }
        }
    }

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

extension ProjectAndTitleTests {
    func testPersonalAndWorkspaceGuidesAreOrderedBoundedAndDistinct() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let support = fixture.root.appendingPathComponent("support")
        let workspace = fixture.root.appendingPathComponent("project")
        try fixture.write("AGENTS.md", "outside selected project")
        try fixture.write("support/Talos/AGENTS.md", "fallback")
        try fixture.write("support/Talos/AGENTS.override.md", "personal override")
        try fixture.write("project/AGENTS.md", "project rule")
        let prompt = try XCTUnwrap(ProjectInstructions.load(in: workspace, support: support))
        XCTAssertTrue(prompt.contains("personal override"))
        XCTAssertTrue(prompt.hasSuffix("project rule"))
        XCTAssertFalse(prompt.contains("fallback"))
        XCTAssertFalse(prompt.contains("outside selected project"))
        XCTAssertEqual(ProjectInstructions.sources(in: workspace, support: support).map(\.lastPathComponent),
                       ["AGENTS.override.md", "AGENTS.md"])
        try fixture.write("project/AGENTS.md", "personal override")
        XCTAssertEqual(ProjectInstructions.sources(in: workspace, support: support).map(\.lastPathComponent), ["AGENTS.md"])
        try fixture.write("project/AGENTS.md", String(repeating: "a", count: 30_000))
        XCTAssertFalse(try XCTUnwrap(ProjectInstructions.load(in: workspace, support: support)).contains("personal override"))
        try fixture.write("project/source/AGENTS.md", "shared guide")
        try fixture.write("project/source/core/AGENTS.md", "shared guide")
        let nested = ProjectInstructions.nested(in: workspace.appendingPathComponent("source/core"), workspace: workspace)
        XCTAssertEqual(nested.components(separatedBy: "shared guide").count, 2)
        XCTAssertTrue(nested.contains("source/core/AGENTS.md"))
    }

    @MainActor
    func testSkillInvocationRespectsUserAndModelVisibilityAndLiteralArguments() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = fixture.root.appendingPathComponent("personal")
        try fixture.write(".claude/commands/check.md", """
        ---
        name: 'Check Work'
        description: >-
          Review --- text
          with: context
        disable-model-invocation: true
        ---
        Check $ARGUMENTS then $ARGUMENTS
        """.replacingOccurrences(of: "\n", with: "\r\n"))
        try fixture.write(".claude/skills/details/SKILL.md", "---\nuser-invocable: false\n---\nDeep context")
        try fixture.write(".agents/skills/prepare/SKILL.md", "Plan the changes")
        try fixture.write(".agents/skills/prepare/agents/openai.yaml", "policy:\n  allow_implicit_invocation: false")
        try fixture.write(".talos/skills/normal/SKILL.md", "Inspect the diff")
        let store = SkillStore(directory: directory, defaults: defaults)
        store.reload(workspace: fixture.root)
        XCTAssertEqual(store.skills.count, 4)
        XCTAssertEqual(Set(store.enabled.map(\.name)), ["normal", "details"])
        let manual = try XCTUnwrap(store.skills.first { $0.name == "Check Work" })
        XCTAssertEqual(manual.description, "Review --- text with: context")
        XCTAssertNil(manual.read())
        XCTAssertThrowsError(try Skill.resolve(manual.path, in: store.skills))
        XCTAssertThrowsError(try store.invocation("details"))
        XCTAssertThrowsError(try store.invocation("\"Check Work"))
        let prompt = try store.invocation("\"check work\" $HOME !value")
        XCTAssertTrue(prompt.hasSuffix("Check $HOME !value then $HOME !value"))
        XCTAssertFalse(prompt.contains("disable-model-invocation"))
        XCTAssertTrue(try store.invocation("prepare updates").contains("Plan the changes\n\nTask:\nupdates"))
        XCTAssertThrowsError(try store.invocation("\"Check Work\" " + String(repeating: "x", count: 160_000)))
        store.setEnabled(manual, false)
        let restored = SkillStore(directory: directory, defaults: defaults)
        restored.reload(workspace: fixture.root)
        XCTAssertThrowsError(try restored.invocation("\"Check Work\""))
    }

    @MainActor
    func testSkillAmbiguitySymlinkAndStaleControlHandling() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("personal/inspect/SKILL.md", "Personal")
        try fixture.write("workspace/.agents/skills/Inspect/SKILL.md", "Project")
        try fixture.write("workspace/.claude/commands/broken.md", "---\nmissing: closing delimiter")
        try fixture.write("outside/private/SKILL.md", "Private")
        let project = fixture.root.appendingPathComponent("workspace")
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent(".claude/skills"),
                                                   withDestinationURL: fixture.root.appendingPathComponent("outside"))
        let personal = fixture.root.appendingPathComponent("personal")
        let store = SkillStore(directory: personal)
        store.reload(workspace: project, extraDirectories: [personal])
        XCTAssertEqual(store.skills.count, 2)
        XCTAssertThrowsError(try Skill.resolve("INSPECT", in: store.enabled))
        XCTAssertThrowsError(try store.invocation("inspect"))
        let skill = try XCTUnwrap(store.skills.first { $0.name == "Inspect" })
        XCTAssertEqual(try Skill.resolve(skill.path, in: store.enabled).read(), "Project")
        XCTAssertTrue(try store.invocation("\"\(skill.path)\"").hasSuffix("Project"))
        try fixture.write("workspace/.agents/skills/Inspect/agents/openai.yaml", "policy:\n  allow_implicit_invocation: false")
        XCTAssertNil(skill.read())
        store.reload(workspace: project)
        XCTAssertEqual(try Skill.resolve("inspect", in: store.enabled).read(), "Personal")
    }

    func testMarkdownSpecialistsRespectReadOnlyScopeAndRejectUnsupportedRoutes() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        func write(_ name: String, _ fields: String) throws {
            try fixture.write(".claude/agents/\(name).md",
                              "---\nname: \(name)\ndescription: Inspect code\n\(fields)\n---\nReview changes")
        }
        try write("reviewer", "tools: Read, Grep\nmodel: inherit")
        try write("editor", "tools: Read, Edit")
        try write("remote", "model: other")
        try write("hidden", "hooks:\n  Stop: []")
        try write("inventory", "tools: Glob")
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent(".claude/agents/alias.md"),
                                                   withDestinationURL: fixture.root.appendingPathComponent(".claude/agents/reviewer.md"))
        let catalog = SpecialistCatalog.load(in: fixture.root, userDirectory: nil)
        let agent = try XCTUnwrap(catalog.resolve("reviewer"))
        XCTAssertNil(agent.provider)
        XCTAssertEqual(agent.instructions, "Review changes")
        XCTAssertEqual(agent.tools, [.readFile, .searchFiles])
        XCTAssertEqual(try catalog.resolve("inventory")?.tools, [.listFiles])
        XCTAssertFalse(catalog.prompt.contains("Review changes"))
        for id in ["editor", "remote", "hidden", "alias"] {
            XCTAssertThrowsError(try catalog.resolve(id))
        }
    }
}
