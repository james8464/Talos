import XCTest

final class GitHubAndCodeTests: XCTestCase {
    func testReviewScopesAreReadOnlyAndConfinedToSelectedFolder() async throws {
        let repo = try TestWorkspace()
        defer { repo.remove() }
        _ = try repo.git(["init", "-b", "main"])
        let commit = ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m"]
        try repo.write("app/state.txt", "initial\n")
        try repo.write("other.txt", "sibling\n")
        _ = try repo.git(["add", "."])
        _ = try repo.git(commit + ["Initial"])
        _ = try repo.git(["switch", "-c", "feature"])
        try repo.write("app/state.txt", "committed\n")
        try repo.write("other.txt", "outside-project\n")
        _ = try repo.git(["add", "."])
        _ = try repo.git(commit + ["Update"])
        try repo.write("app/state.txt", "staged-content\n")
        _ = try repo.git(["add", "."])
        try repo.write("app/state.txt", "working-content\n")
        try repo.write("other.txt", "outside-again\n")
        let root = repo.root.appendingPathComponent("app")
        let before = try repo.git(["status", "--porcelain"])
        let staged = try await GitService.reviewDiff(in: root, scope: GitReviewScope("--staged"))
        XCTAssertTrue(staged.contains("+staged-content"))
        XCTAssertFalse(staged.contains("working-content"))
        let both = try await GitService.reviewDiff(in: root, scope: GitReviewScope(""))
        XCTAssertTrue(both.contains("+staged-content") && both.contains("+working-content"))
        XCTAssertFalse(both.contains("outside-"))
        for selection in ["--base main", "--commit HEAD"] {
            let diff = try await GitService.reviewDiff(in: root, scope: GitReviewScope(selection))
            XCTAssertTrue(diff.contains("+committed"))
            XCTAssertFalse(diff.contains("outside-") || diff.contains("working-content"))
        }
        for invalid in ["--commit --help", "--base main...HEAD", "--commit HEAD:other.txt", "--base", "--staged more"] {
            XCTAssertThrowsError(try GitReviewScope(invalid))
        }
        XCTAssertEqual(try repo.git(["status", "--porcelain"]), before)
    }

    func testStatusAndDiffPreserveLiteralRenamedPaths() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        _ = try fixture.git(["init", "-b", "main"])
        let original = "old file\nname.txt"
        let destination = "é [new]\nfile.txt"
        try fixture.write(original, "original content\n")
        _ = try fixture.git(["add", "."])
        _ = try fixture.git(["-c", "user.name=Talos Test", "-c", "user.email=fixture@example.invalid", "commit", "-m", "Baseline"])
        _ = try fixture.git(["mv", original, destination])
        let status = await GitService.status(in: fixture.root)
        XCTAssertEqual(status.files.map(\.path), [destination])
        XCTAssertEqual(status.files.first?.status, "R")
        let content = await GitService.diff(in: fixture.root, path: destination)
        XCTAssertTrue(content.contains("original content"), content)
    }

    func testWorktreeRemovalHonorsKeepBranchAndRejectsMismatchedSelection() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let repo = try TestWorkspace(root: fixture.root.appendingPathComponent("repo"))
        _ = try repo.git(["init", "-b", "main"])
        _ = try repo.git(["-c", "user.name=Talos Test", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "Baseline"])
        let tree = try await GitService.createWorktree(in: repo.root, name: "keep", branchPrefix: "fixture/").get()
        let stale = await GitService.removeWorktree(in: repo.root, path: tree.path, branch: "wrong", deleteBranch: true)
        XCTAssertThrowsError(try stale.get())
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path))
        _ = try await GitService.removeWorktree(in: repo.root, path: tree.path, branch: tree.branch).get()
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.path))
        XCTAssertTrue(try repo.git(["branch", "--list", tree.branch]).contains(tree.branch))
    }

    func testPushPublishesOnlyTheRequestedBranchAndSetsUpstream() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let origin = try TestWorkspace(root: fixture.root.appendingPathComponent("origin.git"))
        let checkout = try TestWorkspace(root: fixture.root.appendingPathComponent("checkout"))
        _ = try origin.git(["init", "--bare"])
        _ = try checkout.git(["init", "-b", "main"])
        try checkout.write("fixture.txt", "Only synthetic content\n")
        _ = try checkout.git(["add", "fixture.txt"])
        _ = try checkout.git(["-c", "user.name=Talos Test", "-c", "user.email=fixture@example.invalid",
                              "commit", "-m", "Add fixture"])
        _ = try checkout.git(["switch", "-c", "feature"])
        _ = try checkout.git(["remote", "add", "origin", origin.root.path])

        _ = try await GitHubService.push(in: checkout.root, branch: "feature").get()

        XCTAssertEqual(try origin.git(["for-each-ref", "--format=%(refname)", "refs/heads"]),
                       "refs/heads/feature\n")
        XCTAssertEqual(try checkout.git(["rev-parse", "--abbrev-ref", "@{upstream}"]), "origin/feature\n")
        XCTAssertEqual(try origin.git(["show", "feature:fixture.txt"]), "Only synthetic content\n")
    }

    func testGitHubAPIEndpointMatchesOriginBeforeAuthentication() throws {
        let repo = try XCTUnwrap(GitHubService.parseRemote("ssh://git@ssh.github.com:443/owner/repo.git"))
        XCTAssertEqual(repo.host, "github.com")
        XCTAssertEqual(try repo.apiEndpoint(configured: "https://api.github.com"), "https://api.github.com")
        for invalid in ["http://api.github.com", "https://api.github.com.example.org", "https://name@api.github.com",
                        "https://api.github.com?override=true"] {
            XCTAssertThrowsError(try repo.apiEndpoint(configured: invalid))
        }
        let enterprise = try XCTUnwrap(GitHubService.parseRemote("git@github.example.org:owner/repo.git"))
        XCTAssertEqual(try enterprise.apiEndpoint(configured: "https://api.github.com"), "https://github.example.org/api/v3")
        XCTAssertThrowsError(try enterprise.apiEndpoint(configured: "https://github.example.net/api/v3"))
        XCTAssertNil(GitHubService.parseRemote("https://github.com/owner/repo/issues"))
    }

    func testPullRequestRefreshDistinguishesAnEmptyListFromAnAPIFailure() async throws {
        let session = MockHTTPProtocol.session()
        defer { session.invalidateAndCancel() }
        let service = GitHubService(apiBase: "https://api.github.com",
                                    token: "fixture", session: session)
        let repo = GitHubRepository(owner: "fixture", name: "project")
        MockHTTPProtocol.registry.set { request in
            if request.url?.path.hasSuffix("/pulls") == true { return try MockHTTPResponse(200, []) }
            return try MockHTTPResponse(200, ["default_branch": "trunk"])
        }
        let state = try await service.pullRequestState(repository: repo, branch: "feature")
        XCTAssertEqual(state.base, "trunk")
        XCTAssertNil(state.open)
        MockHTTPProtocol.registry.set { request in
            if request.url?.path.hasSuffix("/pulls") == true {
                return try MockHTTPResponse(403, ["message": "Pull request access denied"])
            }
            return try MockHTTPResponse(200, ["default_branch": "trunk"])
        }
        do {
            _ = try await service.pullRequestState(repository: repo, branch: "feature")
            XCTFail("An API error must not be treated as an empty pull request list")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Pull request access denied")
        }
    }

    func testGitHubDraftReviewAndAuthenticationPayloads() async throws {
        let session = MockHTTPProtocol.session(); defer { session.invalidateAndCancel() }
        let service = GitHubService(apiBase: "https://fixture.invalid/api/v3",
                                    token: "fixture-token", session: session)
        let repo = GitHubRepository(owner: "fixture", name: "project")
        MockHTTPProtocol.registry.set { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            XCTAssertEqual(request.url?.path, "/api/v3/repos/fixture/project/pulls")
            let body = try MockHTTPProtocol.body(request)
            XCTAssertEqual(body["draft"] as? Bool, true)
            XCTAssertEqual(body["head"] as? String, "feature")
            return try MockHTTPResponse(201, ["number": 7, "title": "Draft", "draft": true,
                "head": ["ref": "feature", "sha": "fixture-pr-head"], "base": ["ref": "main"],
                "html_url": "https://fixture.invalid/pull/7"])
        }
        let pull = try await service.createPullRequest(repository: repo, title: "Draft", body: "Synthetic review",
                                                        head: "feature", base: "main", draft: true)
        XCTAssertEqual(pull.number, 7)
        XCTAssertTrue(pull.draft)
        MockHTTPProtocol.registry.set { request in
            XCTAssertTrue(request.url?.path.hasSuffix("/pulls/7/reviews") == true)
            let body = try MockHTTPProtocol.body(request)
            XCTAssertEqual(body["event"] as? String, "COMMENT")
            XCTAssertEqual(body["commit_id"] as? String, "fixture-pr-head")
            let comments = try XCTUnwrap(body["comments"] as? [[String: Any]])
            XCTAssertEqual(comments.first?["line"] as? Int, 3)
            XCTAssertEqual(comments.first?["side"] as? String, "RIGHT")
            return try MockHTTPResponse(200, ["html_url": "https://fixture.invalid/review/1"])
        }
        let url = try await service.submitReview(repository: repo, number: 7, event: "COMMENT", body: "Fixture",
            comments: [GitHubReviewCommentInput(path: "main.swift", line: 3, body: "Check this")],
            commitID: try XCTUnwrap(pull.headSHA))
        XCTAssertTrue(url.contains("review/1"))
    }

    func testGitHubRejectsAuthenticationAndValidationFailures() async throws {
        let session = MockHTTPProtocol.session(); defer { session.invalidateAndCancel() }
        let service = GitHubService(apiBase: "https://fixture.invalid", token: "fixture", session: session)
        let repo = GitHubRepository(owner: "fixture", name: "project")
        for status in [401, 403, 422, 500] {
            MockHTTPProtocol.registry.set { _ in
                try MockHTTPResponse(status, ["message": "Fixture failure", "errors": [["message": "Specific reason"]]])
            }
            do {
                _ = try await service.defaultBranch(repository: repo)
                XCTFail("HTTP \(status) must fail")
            } catch { XCTAssertTrue(error.localizedDescription.contains("Specific reason")) }
        }
    }

    func testGitHubRemoteParsingDoesNotConfuseOtherHosts() {
        XCTAssertEqual(GitHubService.parseRemote("git@github.com:owner/repo.git")?.fullName, "owner/repo")
        XCTAssertEqual(GitHubService.parseRemote("ssh://git@github.com/owner/repo.git")?.fullName, "owner/repo")
        XCTAssertNil(GitHubService.parseRemote("https://notgithub.example/owner/repo.git"))
        XCTAssertNil(GitHubService.parseRemote("git@gitlab.com:owner/repo.git"))
        XCTAssertNil(GitHubService.parseRemote("https://example.com/github.com/owner/repo"))
    }

    func testRealCodeCompileEditRunAndGitWorktreeRoundTrip() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let repository = try TestWorkspace(root: fixture.root.appendingPathComponent("repository"))
        _ = try repository.git(["init", "-b", "main"])
        _ = try repository.git(["config", "user.name", "Talos Validation"])
        _ = try repository.git(["config", "user.email", "validation@example.invalid"])
        let source = try DocumentWriter.create(name: "main.swift", format: "txt", content: "print(6 * 7)\n", in: repository.root)
        let binary = fixture.root.appendingPathComponent("program")
        _ = try repository.run("/usr/bin/xcrun", ["swiftc", "-module-cache-path", fixture.root.appendingPathComponent("module-cache").path, source.path, "-o", binary.path])
        XCTAssertEqual(try repository.run(binary.path, []).trimmingCharacters(in: .whitespacesAndNewlines), "42")
        _ = try await GitService.stageAll(in: repository.root).get()
        _ = try await GitService.commit(in: repository.root, message: "Fixture baseline").get()
        let status = await GitService.status(in: repository.root)
        XCTAssertTrue(status.isRepository)
        XCTAssertFalse(status.hasChanges)
        let worktree = try await GitService.createWorktree(in: repository.root, name: "change", branchPrefix: "validation/").get()
        let branch = try TestWorkspace(root: URL(fileURLWithPath: worktree.path))
        try branch.write("main.swift", "print(7 * 7)\n")
        _ = try await GitService.stageAll(in: branch.root).get()
        _ = try await GitService.commit(in: branch.root, message: "Fixture change").get()
        _ = try await GitService.mergeWorktree(in: repository.root, branch: worktree.branch).get()
        XCTAssertEqual(try String(contentsOf: source), "print(7 * 7)\n")
        let worktrees = await GitService.listWorktrees(in: repository.root)
        XCTAssertEqual(worktrees.count, 2)
    }

    func testWorktreeUsesPinnedRevisionAfterMainAdvances() async throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let repository = try TestWorkspace(root: fixture.root.appendingPathComponent("repository"))
        _ = try repository.git(["init", "-b", "main"])
        _ = try repository.git(["config", "user.name", "Talos Validation"])
        _ = try repository.git(["config", "user.email", "validation@example.invalid"])
        try repository.write("state.txt", "baseline")
        _ = try repository.git(["add", "."])
        _ = try repository.git(["commit", "-m", "Baseline"])
        let head = await GitService.headRevision(in: repository.root)
        let revision = try XCTUnwrap(head)
        try repository.write("state.txt", "main advanced")
        _ = try repository.git(["commit", "-am", "Advance"])
        let worktree = try await GitService.createWorktree(in: repository.root, name: "pinned",
                                                           branchPrefix: "validation/", baseRevision: revision).get()
        let file = URL(fileURLWithPath: worktree.path).appendingPathComponent("state.txt")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "baseline")
    }

    func testSemanticRankingOnlyDownweightsTestSourcesForImplementationQueries() {
        for path in ["/repo/Tests/ToolExecutionTests.swift", "/repo/src/widget.spec.ts", "/repo/src/test_widget.py"] {
            let file = URL(fileURLWithPath: path)
            XCTAssertLessThan(SemanticIndex.sourceWeight(for: file, prioritizeTests: false), 1)
            XCTAssertEqual(SemanticIndex.sourceWeight(for: file, prioritizeTests: true), 1)
        }
        let implementation = URL(fileURLWithPath: "/repo/src/Contest.swift")
        XCTAssertEqual(SemanticIndex.sourceWeight(for: implementation, prioritizeTests: false), 1)
    }

    func testSemanticSearchRecognizesExplicitComponentReferences() {
        XCTAssertEqual(SemanticIndex.explicitComponentNames(in: "store credentials in the Keychain"), ["keychain"])
        XCTAssertEqual(SemanticIndex.explicitComponentNames(in: "look up diagnostics via LSPService"), ["lspservice"])
        XCTAssertTrue(SemanticIndex.explicitComponentNames(in: "browser debugging over a local socket").isEmpty)
    }

    func testSemanticRankingRewardsTermsOnOneSymbolWithoutCombiningUnrelatedNames() {
        let query = SemanticIndex.tokens("dispatch events")
        let implementation = SemanticIndex.declarations("""
        // UI callback
        @MainActor private static func dispatchEvent(_ event: Event) {}
        """)
        let unrelated = SemanticIndex.declarations("""
        func dispatchMessage() {}
        struct EventObserver {}
        """)
        XCTAssertEqual(implementation.count, 1)
        XCTAssertEqual(unrelated.count, 2)
        XCTAssertGreaterThan(SemanticIndex.declarationScore(implementation, query: query),
                             SemanticIndex.declarationScore(unrelated, query: query))
        XCTAssertEqual(SemanticIndex.declarationScore([], query: query), 0)
        XCTAssertEqual(SemanticIndex.declarationScore(implementation, query: []), 0)
    }

    func testSemanticIndexFindsThreeLetterWordsInTheirPluralForms() {
        XCTAssertTrue(SemanticIndex.tokens("adds").contains("add"))
        XCTAssertTrue(SemanticIndex.tokens("log").isSubset(of: SemanticIndex.tokens("logs")))
        XCTAssertFalse(SemanticIndex.tokens("pass").contains("pas"))
    }

    func testSemanticIndexRespectsGitIgnoresAndDropsNewlyIgnoredContents() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let project = try TestWorkspace(root: fixture.root.appendingPathComponent("project"))
        let cache = fixture.root.appendingPathComponent("cache")
        let index = SemanticIndex(cacheDirectory: cache)
        let status = await index.status(workspace: project.root)
        guard status.embedding != "unavailable" else { throw XCTSkip("System word embeddings are unavailable.") }
        _ = try project.run("/usr/bin/sandbox-exec", [
            "-p", "(version 1)(allow default)(deny network*)",
            "/usr/bin/git", "init", "--quiet", "--template=", "-b", "main"
        ])
        try project.write(".gitignore", "private/\n")
        try project.write("src/.gitignore", "*.swift\n!Commands.swift\n")
        let source = String(repeating: "// Browser commands validate input before selecting a control.\n", count: 4)
        for path in ["src/Commands.swift", "src/Hidden.swift", "private/Commands.swift"] {
            try project.write(path, source)
        }
        let visible = try await index.search(query: "browser command", workspace: project.root)
        XCTAssertEqual(visible.hits.map(\.path), ["src/Commands.swift"])
        try project.write("src/.gitignore", "*.swift\n")
        let stale = await index.status(workspace: project.root)
        XCTAssertTrue(stale.isStale)
        let hidden = try await index.search(query: "browser command", workspace: project.root)
        XCTAssertEqual(hidden.status.files, 0)
        XCTAssertTrue(hidden.hits.isEmpty)
        try project.write("src/.gitignore", "*.swift\n!Commands.swift\n")
        let reopened = SemanticIndex(cacheDirectory: cache)
        let restored = try await reopened.search(query: "browser command", workspace: project.root)
        XCTAssertEqual(restored.status.files, 1)
        XCTAssertEqual(restored.status.cachedFiles, 0)
    }

    func testSemanticSearchScopesAndInvalidatesSameSizeReplacementWithRestoredDate() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let project = try TestWorkspace(root: fixture.root.appendingPathComponent("project"))
        let cache = fixture.root.appendingPathComponent("cache")
        let index = SemanticIndex(cacheDirectory: cache)
        let status = await index.status(workspace: project.root)
        guard status.embedding != "unavailable" else { throw XCTSkip("System word embeddings are unavailable.") }
        let source = String(repeating: "// Browser commands validate input before selecting a control.\n", count: 4)
        let path = "src/Commands.swift"
        for name in [path, "src-old/Commands.swift"] { try project.write(name, source) }
        let scoped = try await index.search(query: "browser command", workspace: project.root, pathPrefix: "./src")
        XCTAssertEqual(scoped.hits.map(\.path), [path])
        let file = project.root.appendingPathComponent(path)
        let date = try XCTUnwrap(file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try project.write(path, source.replacingOccurrences(of: "Browser", with: "Desktop"))
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let stale = await index.status(workspace: project.root)
        XCTAssertTrue(stale.isStale)
        let reopened = SemanticIndex(cacheDirectory: cache)
        for instance in [reopened, index] {
            let changed = try await instance.search(query: "desktop command", workspace: project.root, pathPrefix: file.path)
            XCTAssertEqual(changed.status.cachedFiles, 1)
            XCTAssertEqual(changed.hits.map(\.path), [path])
            XCTAssertTrue(try XCTUnwrap(changed.hits.first).text.contains("Desktop"))
        }
    }

    func testSemanticIndexDoesNotRebuildForUnindexableFiles() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let project = try TestWorkspace(root: fixture.root.appendingPathComponent("project"))
        try project.write("empty.swift", "")
        try project.write("oversized.swift", String(repeating: "x", count: 300_001))
        try project.write("Commands.swift", String(repeating: "// Browser commands validate input before selecting a control.\n", count: 4))
        let outside = fixture.root.appendingPathComponent("private.swift")
        try Data(String(repeating: "// Browser commands interact with private controls outside the workspace.\n", count: 4).utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: project.root.appendingPathComponent("linked.swift"), withDestinationURL: outside)
        let index = SemanticIndex.shared
        let availability = await index.status(workspace: project.root)
        guard availability.embedding != "unavailable" else { throw XCTSkip("System word embeddings are unavailable.") }
        let initial = try await index.rebuild(workspace: project.root)
        XCTAssertEqual(initial.files, 1)
        XCTAssertFalse(initial.isStale)
        let next = try await index.search(query: "browser command", workspace: project.root, limit: 3)
        XCTAssertEqual(next.status.builtAt, initial.builtAt)
        XCTAssertEqual(next.hits.map(\.path), ["Commands.swift"])

        let commands = project.root.appendingPathComponent("Commands.swift")
        let originalDate = try XCTUnwrap(commands.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try project.write("Commands.swift", String(repeating: "// Desktop commands validate input before selecting a control.\n", count: 4))
        try FileManager.default.setAttributes([.modificationDate: originalDate.addingTimeInterval(0.1)], ofItemAtPath: commands.path)
        let changed = await index.status(workspace: project.root)
        XCTAssertTrue(changed.isStale)
    }

    func testWorkspacePathRejectsTraversalAndSymlinkEscapes() throws {
        let fixture = try TestWorkspace(); defer { fixture.remove() }
        let root = fixture.root.appendingPathComponent("project")
        let outside = fixture.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertFalse(WorkspacePath.contains(root.appendingPathComponent("link/secret.txt"), in: root))
        XCTAssertFalse(WorkspacePath.contains(root.appendingPathComponent("../outside/file.txt"), in: root))
        XCTAssertFalse(WorkspacePath.contains(fixture.root.appendingPathComponent("project-other/file"), in: root))
        XCTAssertThrowsError(try DocumentWriter.create(name: "link/file.md", format: "md", content: "Outside", in: root))
        XCTAssertThrowsError(try DocumentWriter.create(name: "../outside/file.md", format: "md", content: "Outside", in: root))
        let file = try DocumentWriter.create(name: "notes/café.md", format: "md", content: "Inside", in: root)
        XCTAssertEqual(try String(contentsOf: file), "Inside")
    }
}
