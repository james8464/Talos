import XCTest

final class InteractionTests: XCTestCase {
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
