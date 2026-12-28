import XCTest

final class InteractionTests: XCTestCase {
    func testProjectFileSearchFindsDeepPathsAndSkipsPrivateEntries() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let deep = "a/b/c/d/e/f/Café.swift"
        for path in [deep, "CafeBar.swift", "OtherCafe.txt", "Cafe/Note.txt",
                     ".config/Cafe.txt", "node_modules/Cafe.swift", ".git/Cafe"] {
            let file = root.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "unindexed contents".write(to: file, atomically: true, encoding: .utf8)
        }
        try fm.createSymbolicLink(at: root.appendingPathComponent("CafeAlias"), withDestinationURL: root)
        let search = ProjectFileSearch()
        let byPath = try await search.results(in: root, matching: "E/F/CAFE")
        XCTAssertEqual(byPath.paths, [deep])
        let ranked = try await search.results(in: root, matching: "cafe")
        XCTAssertEqual(ranked.paths, ["CafeBar.swift", deep, "OtherCafe.txt", "Cafe/Note.txt"])
        XCTAssertFalse(ranked.partial)
        let exact = try await search.results(in: root, matching: "cafe.swift")
        XCTAssertEqual(exact.paths, [deep])
        let limited = try await search.results(in: root, matching: "cafe", limit: 1)
        XCTAssertTrue(limited.hasMore)
        XCTAssertEqual(limited.paths, ["CafeBar.swift"])
        let partial = try await ProjectFileSearch(maxEntries: 0).results(in: root, matching: "cafe")
        XCTAssertTrue(partial.partial)
        let contents = try await search.results(in: root, matching: "unindexed contents")
        XCTAssertTrue(contents.paths.isEmpty)
    }

    func testProjectFileReferencePreservesDraftAndRejectsStaleOrExternalFiles() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("workspace", isDirectory: true)
        let file = root.appendingPathComponent("Sources/Read me.md")
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "private data".write(to: file, atomically: true, encoding: .utf8)
        let path = "\"Sources/Read me.md\""
        XCTAssertEqual(ProjectFileTree.insertingReference(to: file, in: root, draft: "See"), "See " + path)
        XCTAssertEqual(ProjectFileTree.insertingReference(to: file, in: root, draft: "See\n"), "See\n" + path)
        XCTAssertEqual(ProjectFileTree.insertingReference(to: file, in: root, draft: ""), path)
        let outside = base.appendingPathComponent("outside.md")
        try fm.moveItem(at: file, to: outside)
        XCTAssertNil(ProjectFileTree.insertingReference(to: file, in: root, draft: ""))
        XCTAssertNil(ProjectFileTree.insertingReference(to: outside, in: root, draft: ""))
        try fm.createSymbolicLink(at: file, withDestinationURL: outside)
        XCTAssertNil(ProjectFileTree.insertingReference(to: file, in: root, draft: ""))
    }

    func testChatFindSearchesRenderedMessagesInOrderAndWraps() throws {
        let user = ChatMessage(role: .user, text: "CAFÉ café")
        let reply = ChatMessage(role: .assistant, text: "☕️ **café** [link](https://cafe.test)\n```swift\nlet cafe = 1\n```")
        let tool = ChatMessage(role: .tool, text: "cafe", toolName: "shell")
        let messages = [ChatMessage(role: .system, text: "cafe"), user, reply, tool]
        var results = TranscriptFindResults.search("cafe", in: messages)
        XCTAssertEqual(results.count, 5)
        XCTAssertEqual(results.current?.messageID, user.id)
        results.move(by: 1)
        let second = try XCTUnwrap(results.current)
        XCTAssertEqual(String(second.text[second.range]), "café")
        results.move(by: 1)
        let prose = try XCTUnwrap(results.current)
        XCTAssertEqual(prose.messageID, reply.id)
        let rendered = TranscriptParser.inlineMarkdown(TranscriptParser.blocks(reply.text)[0].text)
        let range = try XCTUnwrap(prose.highlightRange(in: rendered))
        XCTAssertEqual(String(rendered[range].characters), "café")
        XCTAssertNil(prose.highlightRange(in: AttributedString("changed")))
        results.move(by: 1)
        XCTAssertEqual(results.current?.blockID, 1)
        results.move(by: 1)
        XCTAssertEqual(results.current?.messageID, tool.id)
        results.move(by: 1)
        XCTAssertEqual(results.index, 0)
        results.move(by: -1)
        XCTAssertEqual(results.index, 4)
    }

    func testChatFindIgnoresBlankQueriesAndHiddenPayloads() {
        var message = ChatMessage(role: .user, text: "hello world")
        message.attachmentText = "hidden"
        for query in ["", " ", "hidden"] {
            var results = TranscriptFindResults.search(query, in: [message])
            results.move(by: -1)
            XCTAssertNil(results.current)
            XCTAssertEqual(results.count, 0)
        }
    }

    func testPaletteSelectionHandlesFilteredAndEmptyResults() {
        XCTAssertNil(ResultSelection.move("old", by: 1, in: []))
        XCTAssertEqual(ResultSelection.move("old", by: 1, in: ["new", "settings"]), "new")
        XCTAssertEqual(ResultSelection.move("new", by: -1, in: ["new", "settings"]), "new")
        XCTAssertEqual(ResultSelection.move("new", by: 1, in: ["new", "settings"]), "settings")
        XCTAssertEqual(ResultSelection.move("settings", by: 1, in: ["new", "settings"]), "settings")
    }

    func testFencedCodePreservesWhitespaceAndSeparatesProse() {
        let blocks = TranscriptParser.blocks("Before\n\n```swift\n  let value = 1\n\n  print(value)\n```\nAfter")
        XCTAssertEqual(blocks.count, 3)
        XCTAssertEqual(blocks[1].kind, .code(language: "swift"))
        XCTAssertEqual(blocks[1].text, "  let value = 1\n\n  print(value)")
        XCTAssertEqual(blocks[2].text, "After")
    }

    func testStreamingUnclosedCodeRetainsIdentity() {
        let partial = TranscriptParser.blocks("Example\n```sh\necho hel")
        let complete = TranscriptParser.blocks("Example\n```sh\necho hello\n```")
        XCTAssertEqual(partial.last?.id, complete.last?.id)
        XCTAssertEqual(partial.last?.kind, .code(language: "sh"))
        XCTAssertEqual(partial.last?.text, "echo hel")
    }

    func testLongFenceCanContainShorterOrDifferentFences() {
        let blocks = TranscriptParser.blocks("````markdown\n```swift\nlet x = 1\n```\n~~~\n````")
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].text, "```swift\nlet x = 1\n```\n~~~")
    }

    func testTildeFenceAndIndentedFence() {
        XCTAssertEqual(TranscriptParser.blocks("  ~~~python\nprint(1)\n  ~~~").first?.kind,
                       .code(language: "python"))
        XCTAssertEqual(TranscriptParser.blocks("    ```swift\n    code").first?.kind, .prose)
        XCTAssertTrue(TranscriptParser.blocks("\n  \n").isEmpty)
    }

    func testDraftsKeepTextAndAttachmentsWithTheirTask() {
        let a = UUID(), b = UUID()
        var drafts: [UUID: ComposerDraft] = [:]
        drafts[a] = ComposerDraft(text: "Task A", attachments: [URL(fileURLWithPath: "/tmp/a.swift")])
        drafts[b] = ComposerDraft(text: "Task B")
        drafts[b]?.text += " changed"
        XCTAssertEqual(drafts[a]?.text, "Task A")
        XCTAssertEqual(drafts[a]?.attachments.first?.lastPathComponent, "a.swift")
        XCTAssertTrue(drafts[b]?.attachments.isEmpty == true)
    }

    func testRejectedAndSupersededSlashPromptsKeepTheirDrafts() {
        let paths = [URL(fileURLWithPath: "/tmp/source.swift")]
        let draft = ComposerDraft(text: "/goal test", attachments: paths)
        XCTAssertFalse(draft.shouldClear(accepted: false, currentText: draft.text, currentAttachments: paths))
        XCTAssertFalse(draft.shouldClear(accepted: true, currentText: "/goal test more", currentAttachments: paths))
        XCTAssertFalse(draft.shouldClear(accepted: true, currentText: draft.text, currentAttachments: []))
        XCTAssertTrue(draft.shouldClear(accepted: true, currentText: draft.text, currentAttachments: paths))
    }

    func testContextCountIsReusedDuringUnrelatedUIUpdates() {
        var cache = ContextTokenCache()
        var calculations = 0
        for _ in 0..<5 {
            let count = cache.count(model: "provider/model", texts: ["System", "Question"], hasAttachments: false) {
                calculations += 1
                return 42
            }
            XCTAssertEqual(count, 42)
        }
        XCTAssertEqual(calculations, 1)
    }

    func testContextCountRefreshesForStreamingModelAndAttachmentChanges() {
        var cache = ContextTokenCache()
        var calculations = 0
        func calculate() -> Int { calculations += 1; return calculations }
        XCTAssertEqual(cache.count(model: "a", texts: ["Hel"], hasAttachments: false, calculate: calculate), 1)
        XCTAssertEqual(cache.count(model: "a", texts: ["Hello"], hasAttachments: false, calculate: calculate), 2)
        XCTAssertEqual(cache.count(model: "b", texts: ["Hello"], hasAttachments: false, calculate: calculate), 3)
        XCTAssertEqual(cache.count(model: "b", texts: ["Hello"], hasAttachments: true, calculate: calculate), 4)
        // Removing an attachment must restore the text tokenizer, too.
        XCTAssertEqual(cache.count(model: "b", texts: ["Hello"], hasAttachments: false, calculate: calculate), 5)
    }

}

extension InteractionTests {
    func testResumeSearchFindsOlderMessagesAndProjectsWithoutArchivedChats() {
        let early = Session(title: "Earlier", projectPath: "/tmp/early",
                            messages: [ChatMessage(role: .user, text: "Specific phrase"),
                                       ChatMessage(role: .assistant, text: "Done")],
                            updatedAt: Date(timeIntervalSince1970: 1))
        let recent = Session(title: "Recent", updatedAt: Date(timeIntervalSince1970: 10))
        let archived = Session(title: "Specific phrase", archived: true)
        let all = [early, archived, recent]
        XCTAssertEqual(SessionSearch.results(all, query: "", resuming: true).map(\.id), [recent.id, early.id])
        XCTAssertEqual(SessionSearch.results(all, query: "specific PHRASE", resuming: true), [early])
        XCTAssertEqual(SessionSearch.results(all, query: "/tmp/early", resuming: true), [early])
    }

    func testRemoteCommandLinkRedactedOnDecodeWithoutChangingUserMessages() throws {
        for suffix in ["/?token=fixture", "/#token=fixture"] {
            let text = "Phone control:\nhttp://localhost:8000" + suffix
            let original = [ChatMessage(role: .assistant, text: text, model: "Command"),
                            ChatMessage(role: .user, text: text)]
            let restored = try JSONDecoder().decode([ChatMessage].self, from: JSONEncoder().encode(original))
            XCTAssertFalse(restored[0].text.contains("fixture"))
            XCTAssertEqual(restored[1], original[1])
        }
    }
}
