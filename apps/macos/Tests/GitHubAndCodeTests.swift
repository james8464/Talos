import XCTest

final class GitHubAndCodeTests: XCTestCase {
    func testReviewPreservesDashCombiningMarkEmptyAndBinaryPaths() async throws {
        let repo = try TestWorkspace()
        defer { repo.remove() }
        _ = try repo.git(["init", "-b", "main"])
        let names = ["-", "\u{301}mark", "empty", "binary"]
        for (name, contents) in zip(names, ["dash contents\n", "accent\n", "", "\0binary"]) {
            try repo.write(name, contents)
        }
        let marked = repo.root.appendingPathComponent("\u{301}mark")
        XCTAssertTrue(WorkspacePath.contains(marked, in: repo.root))
        XCTAssertFalse(WorkspacePath.contains(marked, in: repo.root.appendingPathComponent("sibling")))
        let status = await GitService.status(in: repo.root)
        XCTAssertEqual(Set(status.files.map(\.path)), Set(names))
        for item in status.reviewFiles(staged: false) {
            let review = try await GitService.fileReview(in: repo.root, selection: item)
            XCTAssertTrue(review.hunkHeaders.isEmpty)
            let text = review.lines.map(\.text).joined(separator: "\n")
            switch item.path {
            case "-": XCTAssertTrue(text.contains("+dash contents"))
            case "\u{301}mark": XCTAssertTrue(text.contains("+accent"))
            case "empty", "binary": XCTAssertFalse(text.isEmpty || text.contains("@@ "))
            default: XCTFail("Unexpected path: \(item.path)")
            }
        }
    }

    func testIndexActionsRejectCancelledAndStaleReviews() async throws {
        let repo = try TestWorkspace()
        defer { repo.remove() }
        _ = try repo.git(["init", "-b", "main"])
        try repo.write("file", "before\n")
        let initial = await GitService.status(in: repo.root)
        let selected = try XCTUnwrap(initial.reviewFiles(staged: false).first)
        let review = try await GitService.fileReview(in: repo.root, selection: selected)
        try repo.write("file", "same status, different contents\n")
        let stale = await GitService.toggleStage(in: repo.root, selection: selected, review: review)
        XCTAssertThrowsError(try stale.get())
        try repo.write("other", "unexpected\n")
        let batch = await GitService.stageAll(in: repo.root, expected: initial)
        XCTAssertThrowsError(try batch.get())
        let root = repo.root
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await GitService.stageAll(in: root)
        }.value
        XCTAssertThrowsError(try cancelled.get())
        XCTAssertTrue(try repo.git(["diff", "--cached", "--name-only"]).isEmpty)

        _ = try repo.git(["add", "file"])
        let preview = await GitService.status(in: repo.root)
        _ = try repo.git(["add", "other"])
        let commit = await GitService.commit(in: repo.root, message: "Outdated list", expected: preview)
        XCTAssertThrowsError(try commit.get())
        let reset = await GitService.unstageAll(in: repo.root, expected: preview)
        XCTAssertThrowsError(try reset.get())
        XCTAssertEqual(try repo.git(["diff", "--cached", "--name-only"]), "file\nother\n")
    }

    func testMergeGuardsAndConflictRestoreOriginalCheckout() async throws {
        let repo = try TestWorkspace()
        defer { repo.remove() }
        _ = try repo.git(["init", "-b", "main"])
        _ = try repo.git(["config", "user.name", "Test"])
        _ = try repo.git(["config", "user.email", "test@example.invalid"])
        try repo.write("source", "base\n")
        _ = try repo.git(["add", "."])
        _ = try repo.git(["commit", "-m", "Base"])
        _ = try repo.git(["switch", "-c", "topic"])
        try repo.write("source", "topic\n")
        _ = try repo.git(["commit", "-am", "Topic"])
        _ = try repo.git(["switch", "main"])
        try repo.write("source", "main\n")
        let dirty = await GitService.mergeWorktree(in: repo.root, branch: "topic")
        XCTAssertThrowsError(try dirty.get())
        XCTAssertEqual(try String(contentsOf: repo.root.appendingPathComponent("source"), encoding: .utf8), "main\n")
        _ = try repo.git(["commit", "-am", "Main"])
        let head = try repo.git(["rev-parse", "HEAD"])
        for branch in ["  ", "main", "topic"] {
            let result = await GitService.mergeWorktree(in: repo.root, branch: branch)
            XCTAssertThrowsError(try result.get())
            XCTAssertEqual(try repo.git(["rev-parse", "HEAD"]), head)
            XCTAssertEqual(try repo.git(["status", "--porcelain"]), "")
            XCTAssertFalse(FileManager.default.fileExists(atPath: repo.root.appendingPathComponent(".git/MERGE_HEAD").path))
        }
    }

    func testNestedWorktreeMergePreservesExistingMergeAndStagedResolutions() async throws {
        let repo = try TestWorkspace()
        defer { repo.remove() }
        _ = try repo.git(["init", "-b", "main"])
        _ = try repo.git(["config", "user.name", "Test"])
        _ = try repo.git(["config", "user.email", "test@example.invalid"])
        try repo.write("app/source", "base\n")
        _ = try repo.git(["add", "."])
        _ = try repo.git(["commit", "-m", "Base"])
        _ = try repo.git(["switch", "-c", "topic"])
        try repo.write("outside", "branch\n")
        _ = try repo.git(["add", "."])
        _ = try repo.git(["commit", "-m", "Topic"])
        _ = try repo.git(["switch", "main"])
        _ = try repo.git(["merge", "--no-ff", "--no-commit", "topic"])
        try repo.write("outside", "manual resolution\n")
        _ = try repo.git(["add", "outside"])

        let result = await GitService.mergeWorktree(in: repo.root.appendingPathComponent("app"), branch: "topic")
        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(try repo.git(["rev-parse", "MERGE_HEAD"]), try repo.git(["rev-parse", "topic"]))
        XCTAssertEqual(try repo.git(["show", ":outside"]), "manual resolution\n")
    }

    func testHunksStageAndUnstageOnlySelectedLinesInNestedWorkspace() async throws {
        let repo = try TestWorkspace()
        defer { repo.remove() }
        _ = try repo.git(["init", "-b", "main"])
        let root = repo.root.appendingPathComponent("nested project")
        let path = "nested project/src/[name]\nfile.txt"
        // The lines around the second hunk repeat. A preceding insertion
        // must not shift the target or make Git choose another matching line.
        let base = Array(repeating: "same\n", count: 44)
        var secondOnly = base
        secondOnly[25] = "edited\n"
        let firstOnly = ["new\n"] + base
        let both = ["new\n"] + secondOnly
        try repo.write(path, base.joined())
        try repo.write("sibling.txt", "before\n")
        _ = try repo.git(["add", "."])
        _ = try repo.git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "Initial"])
        try repo.write("sibling.txt", "unrelated\n")
        _ = try repo.git(["add", "sibling.txt"])
        try repo.write(path, both.joined())

        func review(staged: Bool) async throws -> GitFileReview {
            let status = await GitService.status(in: root)
            let selection = try XCTUnwrap(status.reviewFiles(staged: staged).first)
            return try await GitService.fileReview(in: root, selection: selection)
        }
        let working = try await review(staged: false)
        XCTAssertEqual(working.hunkHeaders.count, 2)
        try await GitService.toggleHunk(in: root, review: working, header: XCTUnwrap(working.hunkHeaders.max())).get()
        XCTAssertEqual(try repo.git(["show", ":" + path]), secondOnly.joined())

        let remaining = try await review(staged: false)
        XCTAssertEqual(remaining.hunkHeaders.count, 1)
        try await GitService.toggleHunk(in: root, review: remaining, header: XCTUnwrap(remaining.hunkHeaders.first)).get()
        XCTAssertEqual(try repo.git(["show", ":" + path]), both.joined())

        let index = try await review(staged: true)
        XCTAssertEqual(index.hunkHeaders.count, 2)
        try await GitService.toggleHunk(in: root, review: index, header: XCTUnwrap(index.hunkHeaders.max())).get()
        XCTAssertEqual(try repo.git(["show", ":" + path]), firstOnly.joined())
        XCTAssertEqual(try repo.git(["show", ":sibling.txt"]), "unrelated\n")
        XCTAssertEqual(try String(contentsOf: repo.root.appendingPathComponent(path), encoding: .utf8), both.joined())
    }

    func testHunksRejectStaleOrTruncatedDiffAndPreserveLineEndings() async throws {
        let repo = try TestWorkspace()
        defer { repo.remove() }
        _ = try repo.git(["init", "-b", "main"])
        _ = try repo.git(["config", "core.autocrlf", "false"])
        try repo.write("sample.txt", "one\r\ntwo")
        _ = try repo.git(["add", "."])
        _ = try repo.git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "Initial"])
        try repo.write("sample.txt", "edited\r\ntwo")
        let status = await GitService.status(in: repo.root)
        let selected = try XCTUnwrap(status.reviewFiles(staged: false).first)
        let initial = try await GitService.fileReview(in: repo.root, selection: selected)
        let header = try XCTUnwrap(initial.hunkHeaders.first)
        let invalid = await GitService.toggleHunk(in: repo.root, review: initial, header: header + 1)
        XCTAssertThrowsError(try invalid.get())
        try repo.write("sample.txt", "later\r\nnew end")
        let stale = await GitService.toggleHunk(in: repo.root, review: initial, header: header)
        XCTAssertThrowsError(try stale.get())
        XCTAssertTrue(try repo.git(["diff", "--cached", "--name-only"]).isEmpty)
        let later = try await GitService.fileReview(in: repo.root, selection: selected)
        try await GitService.toggleHunk(in: repo.root, review: later, header: XCTUnwrap(later.hunkHeaders.first)).get()
        XCTAssertEqual(try repo.git(["show", ":sample.txt"]), "later\r\nnew end")
        try repo.write("sample.txt", String(repeating: "text\n", count: 8_000))
        let truncated = try await GitService.fileReview(in: repo.root, selection: selected)
        XCTAssertTrue(truncated.hunkHeaders.isEmpty)
    }

    func testPerFileReviewSeparatesIndexAndWorkingTreeAndUsesLiteralPaths() async throws {
        let repo = try TestWorkspace()
        defer { repo.remove() }
        _ = try repo.git(["init", "-b", "main"])
        let path = ":(glob)*.txt"
        try repo.write(path, "initial\n")
        try repo.write("sibling.txt", "unrelated\n")
        _ = try repo.git(["add", "."])
        _ = try repo.git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "Initial"])
        try repo.write(path, "for-index\n")
        try repo.write("sibling.txt", "other-change\n")
        let first = await GitService.status(in: repo.root)
        let change = try XCTUnwrap(first.reviewFiles(staged: false).first { $0.path == path })
        try await GitService.toggleStage(in: repo.root, selection: change).get()
        XCTAssertEqual(try repo.git(["diff", "--cached", "--name-only"]), path + "\n")

        try repo.write(path, "working-only\n")
        let partial = await GitService.status(in: repo.root)
        let staged = try XCTUnwrap(partial.reviewFiles(staged: true).first)
        let working = try XCTUnwrap(partial.reviewFiles(staged: false).first { $0.path == path })
        XCTAssertEqual(staged.code, "M")
        XCTAssertEqual(working.code, "M")
        let indexDiff = try await GitService.reviewFileDiff(in: repo.root, selection: staged)
        let workDiff = try await GitService.reviewFileDiff(in: repo.root, selection: working)
        XCTAssertTrue(indexDiff.contains("+for-index") && indexDiff.contains("-initial"))
        XCTAssertTrue(workDiff.contains("+working-only") && workDiff.contains("-for-index"))
        XCTAssertFalse(indexDiff.contains("working-only") || workDiff.contains("other-change"))
        try await GitService.toggleStage(in: repo.root, selection: staged).get()
        XCTAssertEqual(try repo.git(["diff", "--cached", "--name-only"]), "")
        XCTAssertEqual(try String(contentsOf: repo.root.appendingPathComponent(path), encoding: .utf8), "working-only\n")
        let stale = await GitService.toggleStage(in: repo.root, selection: staged)
        XCTAssertThrowsError(try stale.get())
    }

    func testNestedReviewProtectsSiblingsAndPreviewsUntrackedFilesOnUnbornBranch() async throws {
        let repo = try TestWorkspace()
        defer { repo.remove() }
        _ = try repo.git(["init", "-b", "main"])
        let root = repo.root.appendingPathComponent("project")
        try repo.write("project/src/a.txt", "preview me\n")
        try repo.write("outside.txt", "sibling\n")
        let status = await GitService.status(in: root)
        XCTAssertEqual(status.files.map(\.path), ["src/a.txt"])
        XCTAssertEqual(status.repositoryPath(for: nil), "project/src/a.txt")
        let file = try XCTUnwrap(status.reviewFiles(staged: false).first)
        let diff = try await GitService.reviewFileDiff(in: root, selection: file)
        XCTAssertTrue(diff.contains("+preview me"), diff)
        XCTAssertEqual(try repo.git(["diff", "--cached", "--name-only"]), "")
        try await GitService.stageAll(in: root).get()
        XCTAssertEqual(try repo.git(["diff", "--cached", "--name-only"]), "project/src/a.txt\n")
        _ = try repo.git(["add", "outside.txt"])
        let blocked = await GitService.commit(in: root, message: "Must exclude staged sibling")
        XCTAssertThrowsError(try blocked.get())
        try await GitService.unstageAll(in: root).get()
        XCTAssertEqual(try repo.git(["diff", "--cached", "--name-only"]), "outside.txt\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("src/a.txt").path))
    }

    func testPerFileStagingDoesNotIncludeReplacedDirectory() async throws {
        let repo = try TestWorkspace()
        defer { repo.remove() }
        _ = try repo.git(["init", "-b", "main"])
        try repo.write("item", "file\n")
        let status = await GitService.status(in: repo.root)
        let original = try XCTUnwrap(status.reviewFiles(staged: false).first)
        try FileManager.default.removeItem(at: repo.root.appendingPathComponent("item"))
        try repo.write("item/other.txt", "unrelated\n")
        let stale = await GitService.toggleStage(in: repo.root, selection: original)
        XCTAssertThrowsError(try stale.get())
        XCTAssertTrue(try repo.git(["diff", "--cached", "--name-only"]).isEmpty)
    }

    func testReviewLineReferencesUseTheCorrectSideAndPreserveDraft() throws {
        let lines = GitReviewLine.parse("""
        diff --git a/a b/a
        --- a/a
        +++ b/a
        @@ -8,2 +12,2 @@
         shared
        ---deleted
        +++added
        \\ No newline at end of file
        @@ -25 +30 @@
        -last
        +replacement
        """)
        let file = GitChangedFile(path: "a\nb", status: "MM", staged: true)
        let index = GitReviewFile(file: file, staged: true)
        let work = GitReviewFile(file: file, staged: false)
        XCTAssertNil(lines[2].reference(for: index))
        XCTAssertEqual(lines[4].oldNumber, 8)
        XCTAssertEqual(lines[4].newNumber, 12)
        XCTAssertEqual(lines[5].reference(for: index), "\"a\\nb\":9 (HEAD)")
        XCTAssertEqual(lines[5].reference(for: work), "\"a\\nb\":9 (index)")
        XCTAssertEqual(lines[6].reference(for: index), "\"a\\nb\":13 (index)")
        XCTAssertNil(lines[7].reference(for: work))
        let reference = try XCTUnwrap(lines.last?.reference(for: work))
        XCTAssertEqual(reference, "\"a\\nb\":30 (working tree)")
        let comment = GitDraftComment(sessionID: UUID(), root: URL(fileURLWithPath: "/"), reference: reference)
        XCTAssertEqual(comment.appending(" Check this. ", to: "Earlier note"), "Earlier note\n\n\(reference)\nCheck this.")
    }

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
        let rename = try XCTUnwrap(status.reviewFiles(staged: true).first)
        XCTAssertEqual(rename.paths, [original, destination])
        try await GitService.toggleStage(in: fixture.root, selection: rename).get()
        XCTAssertTrue(try fixture.git(["diff", "--cached", "--name-only"]).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(destination).path))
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
        _ = try checkout.git(["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                              "tag", "-a", "local-only", "-m", "Keep local"])
        _ = try checkout.git(["config", "push.followTags", "true"])
        _ = try checkout.git(["remote", "add", "origin", origin.root.path])

        _ = try await GitHubService.push(in: checkout.root, branch: "feature").get()

        XCTAssertEqual(try origin.git(["for-each-ref", "--format=%(refname)"]),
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

    func testWorktreeDestinationAvoidsOccupiedNamesAndPreservesBranch() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let repo = fixture.root.appendingPathComponent("repository")
        try fixture.write("repository-task", "keep")
        try fixture.write("repository-task-1/notes", "keep")
        let fallback = await GitService.worktreeDestination(in: repo, name: " . ", branchPrefix: "feature/")
        XCTAssertEqual(fallback.branch, "feature/task")
        XCTAssertEqual(fallback.path, repo.path + "-task-2")
        let named = await GitService.worktreeDestination(in: repo, name: " UI -- Fix ", branchPrefix: "")
        XCTAssertEqual(named.branch, "ui-fix")
        XCTAssertEqual(named.path, repo.path + "-ui-fix")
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

    func testDependencyHintsOmitAmbiguousAndPartialIdentifiers() throws {
        let paths = ["Store.swift", "UI.swift", "lib/Cache.swift", "other/Cache.swift", "File.swift", "Main.swift"]
        let snippets = ["let file = File(); let cache = Cache()", "Store()", "", "", "Restored StoreKit", "Store.load()"]
        let chunks = zip(paths, snippets).map { path, text in
            SemanticChunk(path: path, startLine: 1, endLine: 1, text: text, vector: [], tokens: [],
                          pathTokens: [], basenameTokens: [], declarations: [])
        }
        let result = try SemanticIndex.neighbors(path: "Store.swift", paths: paths, chunks: chunks, limit: 10)
        XCTAssertEqual(result, ["Referenced by: Main.swift", "Referenced by: UI.swift", "References: File.swift"])
        XCTAssertEqual(try SemanticIndex.neighbors(path: "Store.swift", paths: paths, chunks: chunks, limit: 1),
                       ["Referenced by: Main.swift"])
    }

    func testSemanticIndexFindsThreeLetterWordsInTheirPluralForms() {
        XCTAssertTrue(SemanticIndex.tokens("adds").contains("add"))
        XCTAssertTrue(SemanticIndex.tokens("log").isSubset(of: SemanticIndex.tokens("logs")))
        XCTAssertFalse(SemanticIndex.tokens("pass").contains("pas"))
    }

    func testSemanticWindowsCoverLongFilesWithinTheIndexBudget() {
        let line = "let value = readNextRecord()"
        XCTAssertEqual(SemanticIndex.chunkRanges(Array(repeating: line, count: 71)),
                       [0..<40, 30..<70, 60..<71])

        for length in [4_500, 9_000] {
            var lines = Array(repeating: line, count: length)
            // Force short windows around long lines, then check coverage past them.
            for index in 300..<320 { lines[index] = String(repeating: "x", count: 1_900) }
            let ranges = SemanticIndex.chunkRanges(lines)
            XCTAssertLessThanOrEqual(ranges.count, 160)
            XCTAssertEqual(ranges.first?.lowerBound, 0)
            XCTAssertEqual(ranges.last?.upperBound, length)
            for (left, right) in zip(ranges, ranges.dropFirst()) {
                XCTAssertLessThanOrEqual(right.lowerBound, left.upperBound)
                XCTAssertGreaterThan(right.upperBound, left.upperBound)
            }
            for range in ranges {
                XCTAssertLessThanOrEqual(lines[range].joined(separator: "\n").count, 4_000)
            }
        }
    }

    func testSemanticWindowsIsolateAnOversizedLineWithoutDroppingItsNeighbors() {
        let limit = String(repeating: "a", count: 4_000)
        XCTAssertEqual(SemanticIndex.chunkRanges([limit, limit + "b", limit]), [0..<1, 2..<3])
        XCTAssertTrue(SemanticIndex.chunkRanges([]).isEmpty)
    }

    func testShortModuleBoostIsExactAndWeakerThanLongNames() {
        let query = SemanticIndex.exactTerms(in: "Git worktree management by a provider")
        XCTAssertEqual(SemanticIndex.filenameBoost("providers", query: query), 0)
        let short = SemanticIndex.filenameBoost("git", query: query)
        XCTAssertGreaterThan(short, 0)
        XCTAssertLessThan(short, SemanticIndex.filenameBoost("worktree", query: query))
        XCTAssertEqual(SemanticIndex.filenameBoost("github", query: query), 0)
        XCTAssertEqual(SemanticIndex.filenameBoost("git", query: ["github"]), 0)
        XCTAssertEqual(SemanticIndex.filenameBoost("io", query: ["io"]), 0)
    }

    func testRelatedFilesUseOnlyIndexedPaths() async throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        let project = try TestWorkspace(root: fixture.root.appendingPathComponent("sources"))
        let index = SemanticIndex(cacheDirectory: fixture.root.appendingPathComponent("cache"))
        let status = await index.status(workspace: project.root)
        guard status.embedding != "unavailable" else { throw XCTSkip("System word embeddings are unavailable.") }
        try project.write("Formatter.swift", "struct Formatter { let value: String }\n")
        try project.write("Display.swift", "let display = Formatter(value: \"hello\")\n")
        let result = try await index.related(workspace: project.root, path: "./Formatter.swift", limit: 2)
        XCTAssertTrue(result.contains("Display.swift"), result)
        do {
            _ = try await index.related(workspace: project.root, path: "../Formatter.swift", limit: 2)
            XCTFail("Accepted unknown path")
        } catch is SemanticIndexError {}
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

extension GitHubAndCodeTests {
    func testGitHubLineCommentPreservesCommitPathAndRightSide() async throws {
        let session = MockHTTPProtocol.session()
        defer { session.invalidateAndCancel() }
        let service = GitHubService(apiBase: "https://fixture.invalid/api/v3/", token: "fixture", session: session)
        let repo = GitHubRepository(owner: "owner", name: "repo")
        let comment = GitHubReviewCommentInput(path: "Sources/file with spaces.swift", line: 37, body: "Fixture comment")
        for link in ["https://fixture.invalid/comment", ""] {
            MockHTTPProtocol.registry.set { request in
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/api/v3/repos/owner/repo/pulls/12/comments")
                let body = try MockHTTPProtocol.body(request)
                XCTAssertEqual(body["commit_id"] as? String, "snapshot")
                XCTAssertEqual(body["path"] as? String, comment.path)
                XCTAssertEqual(body["line"] as? Int, 37)
                XCTAssertEqual(body["side"] as? String, "RIGHT")
                XCTAssertEqual(body["body"] as? String, comment.body)
                return try MockHTTPResponse(201, link.isEmpty ? [:] : ["html_url": link])
            }
            let result = try await service.addReviewComment(repository: repo, number: 12, commitID: "snapshot", comment: comment)
            XCTAssertEqual(result, link.isEmpty ? "Review comment added." : link)
        }
    }

    func testGitHubMalformedSuccessRepliesDoNotBecomeEmptyListsOrDrafts() async throws {
        let session = MockHTTPProtocol.session()
        defer { session.invalidateAndCancel() }
        let service = GitHubService(apiBase: "https://fixture.invalid", token: "fixture", session: session)
        let repo = GitHubRepository(owner: "owner", name: "repo")
        for (response, message) in [
            (try MockHTTPResponse(200, ["default_branch": ""]), "no default branch"),
            (try MockHTTPResponse(200, []), "unreadable response"),
            (MockHTTPResponse(data: Data("not json".utf8)), "unreadable response")
        ] {
            MockHTTPProtocol.registry.set { _ in response }
            do { _ = try await service.defaultBranch(repository: repo); XCTFail("Malformed branch accepted") }
            catch { XCTAssertTrue(error.localizedDescription.contains(message)) }
        }
        MockHTTPProtocol.registry.set { _ in try MockHTTPResponse(200, [:]) }
        do { _ = try await service.openPullRequests(repository: repo, branch: "topic"); XCTFail("Malformed list accepted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("unreadable response")) }
        do {
            _ = try await service.createPullRequest(repository: repo, title: "Fixture", body: "", head: "topic",
                                                    base: "main", draft: true)
            XCTFail("Malformed draft accepted")
        } catch { XCTAssertTrue(error.localizedDescription.contains("unreadable pull request")) }
        let detail = GitHubService.describe(error: [
            "message": "Invalid comment", "errors": [["code": "missing_field"], ["resource": "ignored"]]
        ], status: 422)
        XCTAssertEqual(detail, "Invalid comment: missing_field")
    }

    func testOriginDetectionAndStaleCheckoutNeverPublish() async throws {
        let workspace = try TestWorkspace()
        defer { workspace.remove() }
        _ = try workspace.git(["init", "-b", "main"])
        _ = try workspace.git(["remote", "add", "origin", "https://github.com/fixture/example.git"])
        let repo = await GitHubService.repository(in: workspace.root)
        XCTAssertEqual(repo?.owner, "fixture")
        XCTAssertEqual(repo?.name, "example")
        _ = try workspace.git(["remote", "set-url", "origin", workspace.root.appendingPathComponent("missing.git").path])
        _ = try workspace.git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                           "commit", "--allow-empty", "-m", "Temporary root"])
        let stale = await GitHubService.push(in: workspace.root, branch: "topic")
        XCTAssertThrowsError(try stale.get()) { XCTAssertTrue($0.localizedDescription.contains("checked out")) }
        let missing = await GitHubService.push(in: workspace.root, branch: "main")
        XCTAssertThrowsError(try missing.get()) { XCTAssertFalse($0.localizedDescription.contains("checked out")) }
    }
}
