import XCTest

final class InteractionTests: XCTestCase {
    func testBrowserInstallerRegistersOnlyItsOwnOriginAndCopiesExtension() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("A test.app")
        let support = root.appendingPathComponent("Application Support")
        let helper = app.appendingPathComponent("Contents/Helpers/TalosNativeHost")
        let assets = app.appendingPathComponent("Contents/Resources/talos-browser")
        let registration = support.appendingPathComponent("Google/Chrome/NativeMessagingHosts/app.talos.native.json")
        XCTAssertThrowsError(try BrowserBridge.install(bundle: app, support: support))
        XCTAssertFalse(fm.fileExists(atPath: registration.path))
        try fm.createDirectory(at: assets, withIntermediateDirectories: true)
        try fm.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: helper)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        for name in BrowserBridge.assets {
            try Data(name.utf8).write(to: assets.appendingPathComponent(name))
        }
        XCTAssertThrowsError(try BrowserBridge.install(bundle: app, support: support))
        XCTAssertFalse(fm.fileExists(atPath: registration.path))
        try Data(#"{"key":"YWJj"}"#.utf8).write(to: assets.appendingPathComponent("manifest.json"))
        let folder = try BrowserBridge.install(bundle: app, support: support)
        XCTAssertEqual(try BrowserBridge.install(bundle: app, support: support), folder)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: folder.path)), Set(BrowserBridge.assets))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: registration)) as? [String: Any])
        XCTAssertEqual(object["type"] as? String, "stdio")
        XCTAssertEqual(object["path"] as? String, helper.path)
        XCTAssertEqual(object["allowed_origins"] as? [String], ["chrome-extension://lkhibglpipabmpokebebeanofnkocccd/"])
    }

    func testBrowserImportUsesOnlyPreviewedTextAndSkipsCredentials() throws {
        let fm = FileManager.default
        let support = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: support) }
        let capture = support.appendingPathComponent("Talos/browser/page-context.json")
        try fm.createDirectory(at: capture.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertThrowsError(try SavedBrowserPage.load(from: support))
        try Data(repeating: 65, count: 1_000_001).write(to: capture)
        XCTAssertThrowsError(try SavedBrowserPage.load(from: support))
        let bytes = try JSONSerialization.data(withJSONObject: [
            "url": "https://name:ignored@example.invalid/private?x=1#secret", "title": "Sentinel",
            "selection": "chosen\n/goal", "text": "unselected"
        ])
        try bytes.write(to: capture)
        let page = try SavedBrowserPage.load(from: support)
        XCTAssertEqual(page.quotation(selectionOnly: true), "example.invalid\n> chosen\n> /goal")
        XCTAssertEqual(page.quotation(selectionOnly: false), "example.invalid\n> unselected")
        try Data("{}".utf8).write(to: capture)
        XCTAssertThrowsError(try SavedBrowserPage.load(from: support))
        XCTAssertEqual(page.excerpt(selectionOnly: true), "chosen\n/goal")
    }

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

    func testOnlyCommandsSubmittingPromptTextCanConsumeAttachments() {
        for command in ["/goal", "/goal-run", "/plan", "/agent", "/chat", "/queue", "/skill"] {
            XCTAssertTrue(ComposerDraft.acceptsAttachments(command: command, body: "task"))
            XCTAssertFalse(ComposerDraft.acceptsAttachments(command: command, body: ""))
        }
        for command in ["/model", "/steer", "/retry", "/terminal", "/side", "/unknown"] {
            XCTAssertFalse(ComposerDraft.acceptsAttachments(command: command, body: "task"))
        }
    }

    func testRecallSkipsHookTextAndRestoresUnsentDraftWhenComposerCloses() {
        let messages = [
            ChatMessage(role: .user, text: "question\n\nHook context:\nhidden"),
            ChatMessage(role: .user, text: "\n\nHook context:\ncontext only")
        ]
        var history = ComposerPromptHistory()
        let unfinished = "  unfinished\nwork  "
        XCTAssertEqual(history.move(.previous, draft: unfinished, messages: messages), "question")
        XCTAssertNil(history.move(.previous, draft: "question", messages: messages))
        XCTAssertEqual(history.unsentDraft(replacing: "question"), unfinished)
        XCTAssertNil(history.unsentDraft(replacing: "edited"))
    }

    func testDictationRevisesOnlyItsOwnWordsAndPreservesManualEdits() {
        let base = "  unfinished\n"
        var speech = DictationText(draft: base)
        XCTAssertEqual(speech.update(transcript: "one", currentDraft: base), base + "one")
        XCTAssertEqual(speech.update(transcript: " one two ", currentDraft: base + "one"), base + "one two")
        XCTAssertNil(speech.update(transcript: "one two three", currentDraft: base + "manual edit"))
        var pending = DictationText(draft: "sent")
        XCTAssertNil(pending.update(transcript: "late partial", currentDraft: ""))
        var inline = DictationText(draft: "hello")
        XCTAssertEqual(inline.update(transcript: "there", currentDraft: "hello"), "hello there")
        XCTAssertEqual(inline.update(transcript: " ", currentDraft: "hello there"), "hello")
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

@MainActor
final class DictationLifecycleTests: XCTestCase {
    private func wait(for ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.userCancelled) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testDeniedPermissionsAndCaptureFailureAllowRetry() async throws {
        var speech = false
        var microphone = false
        var microphoneRequests = 0
        var attempts = 0
        let controller = DictationController(authorizeSpeech: { speech ? .authorized : .denied },
                                             authorizeMicrophone: {
            microphoneRequests += 1
            return microphone ? .authorized : .denied
        }) { _ in
            attempts += 1
            if attempts == 1 { throw CocoaError(.fileReadUnknown) }
            return { _ in }
        }
        controller.start()
        try await wait { controller.error?.contains("Speech recognition") == true }
        XCTAssertEqual(microphoneRequests, 0)
        speech = true
        controller.start()
        try await wait { controller.error?.contains("Microphone") == true }
        XCTAssertEqual(attempts, 0)
        microphone = true
        controller.start()
        try await wait { attempts == 1 && controller.error != nil }
        XCTAssertFalse(controller.isRecording)
        controller.start()
        try await wait { controller.isRecording }
        XCTAssertNil(controller.error)
        XCTAssertEqual(attempts, 2)
        controller.cancel()
    }

    func testCancelWhileAuthorizingSkipsCapture() async throws {
        var pending: CheckedContinuation<Void, Never>?
        var resumed = false
        let controller = DictationController(authorizeSpeech: { .authorized }, authorizeMicrophone: {
            await withCheckedContinuation { pending = $0 }
            resumed = true
            return .denied
        }) { _ in
            XCTFail("Cancelled recording reached capture")
            return { _ in }
        }
        controller.start()
        try await wait { pending != nil }
        controller.cancel()
        pending?.resume()
        try await wait { resumed }
        XCTAssertNil(controller.error)
        XCTAssertFalse(controller.isRecording)
    }

    func testOldResultsCannotReachAnotherChat() async throws {
        var callbacks: [DictationController.Update] = []
        var stopped = [Bool]()
        let controller = DictationController(authorizeSpeech: { .authorized }, authorizeMicrophone: { .authorized }) { update in
            callbacks.append(update)
            return { stopped.append($0) }
        }
        var published = [String]()
        controller.onTranscript = { published.append($0) }
        controller.start()
        try await wait { controller.isRecording }
        callbacks[0]("draft", false, nil)
        controller.cancel()
        XCTAssertEqual(controller.transcript, "")
        controller.start()
        try await wait { controller.isRecording }
        callbacks[0]("stale", true, nil)
        XCTAssertTrue(controller.isRecording)
        callbacks[1]("new", true, nil)
        XCTAssertFalse(controller.isRecording)
        controller.stop()
        XCTAssertEqual(published, ["draft", "new"])
        XCTAssertEqual(stopped, [true, false])
        XCTAssertEqual(controller.transcript, "new")
    }

    func testCaptureErrorsAndCancellationDuringPublication() async throws {
        var callback: DictationController.Update?
        var stopped = [Bool]()
        let controller = DictationController(authorizeSpeech: { .authorized }, authorizeMicrophone: { .authorized }) { update in
            callback = update
            return { stopped.append($0) }
        }
        controller.start()
        try await wait { controller.isRecording }
        callback?("keep", false, NSError(domain: "test", code: 99))
        XCTAssertTrue(controller.error?.contains("Dictation stopped") == true)
        XCTAssertEqual(controller.transcript, "keep")
        controller.start()
        try await wait { controller.isRecording }
        XCTAssertEqual(controller.transcript, "")
        callback?(nil, false, NSError(domain: "test", code: 216))
        XCTAssertNil(controller.error)
        controller.start()
        try await wait { controller.isRecording }
        controller.onTranscript = { [weak controller] _ in controller?.cancel() }
        callback?("discard", true, nil)
        XCTAssertEqual(stopped, [false, false, true])
        XCTAssertEqual(controller.transcript, "")
    }

    func testCaptureStartFailureCanRetryAndCompleteSynchronously() async throws {
        var attempts = 0
        var released = false
        let controller = DictationController(authorizeSpeech: { .authorized }, authorizeMicrophone: { .authorized }) { update in
            attempts += 1
            if attempts == 1 { throw ToolError.message("No input") }
            update("finished", true, nil)
            return { released = $0 }
        }
        controller.start()
        try await wait { controller.error != nil }
        controller.start()
        try await wait { released }
        XCTAssertNil(controller.error)
        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(controller.transcript, "finished")
    }

    func testTranscriptionFinishesOnceAndReleasesOnTimeout() async throws {
        var cancelled = 0
        let text = try await DictationController.recognize { finish in
            finish(.success("first"))
            finish(.failure(CancellationError()))
            return { cancelled += 1 }
        }
        XCTAssertEqual(text, "first")
        XCTAssertEqual(cancelled, 0)
        do {
            _ = try await DictationController.recognize(timeout: .milliseconds(10)) { finish in
                return { cancelled += 1; finish(.success("too late")) }
            }
            XCTFail("No timeout")
        } catch {
            XCTAssertEqual((error as NSError).code, 3)
        }
        XCTAssertEqual(cancelled, 1)
    }

    func testCancellationStopsActiveTranscription() async throws {
        var started = false
        var cancelled = false
        let pending = Task {
            try await DictationController.recognize { _ in
                started = true
                return { cancelled = true }
            }
        }
        try await wait { started }
        pending.cancel()
        do {
            _ = try await pending.value
            XCTFail("Cancellation was ignored")
        } catch is CancellationError {}
        XCTAssertTrue(cancelled)
    }
}
