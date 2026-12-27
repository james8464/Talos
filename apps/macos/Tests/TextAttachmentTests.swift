import XCTest

final class TextAttachmentTests: XCTestCase {
    func testQueuedSourceSurvivesReplacementRelaunchAndFork() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("code.swift", "let original = 21")
        let path = fixture.root.appendingPathComponent("code.swift").path
        var queued = QueuedPrompt(text: "Explain", attachments: [path])
        queued.attachmentText = TextAttachments.capture(queued.attachments)
        try fixture.write("code.swift", "changed")
        var session = Session(title: "Test")
        session.queue = [queued]
        var user = ChatMessage(role: .user, text: queued.text, attachments: queued.attachments)
        user.attachmentText = queued.attachmentText
        let answer = ChatMessage(role: .assistant, text: "OK", isStreaming: true, parentID: user.id)
        session.messages = [user, answer]
        let restored = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(session))
        XCTAssertEqual(restored.queue.first?.attachmentText, queued.attachmentText)
        let copies = ConversationBranching.copy(restored.messages)
        XCTAssertNotEqual(copies[0].id, user.id)
        XCTAssertEqual(copies[1].parentID, copies[0].id)
        XCTAssertFalse(copies[1].isStreaming)
        XCTAssertTrue(copies[0].contextText.contains("let original = 21"))
        XCTAssertFalse(copies[0].contextText.contains("changed"))
        XCTAssertEqual(copies[0].text, "Explain")
        XCTAssertGreaterThan(TokenEstimator.estimate(copies), TokenEstimator.estimate([answer, ChatMessage(role: .user, text: "Explain")]))
        var pages = CompactionPages(copies + [user, answer], characterLimit: 500)
        XCTAssertTrue(try XCTUnwrap(pages.next()).contains("let original = 21"))
    }

    func testSharedLimitAndPartialUTF8() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("a", "abc")
        try fixture.write("b", "é🍏")
        try fixture.write("c", "omitted content")
        let paths = ["a", "b", "c"].map { fixture.root.appendingPathComponent($0).path }
        let text = try XCTUnwrap(TextAttachments.capture(paths, limit: 7))
        XCTAssertTrue(text.contains("abc"))
        XCTAssertTrue(text.contains("é"))
        XCTAssertTrue(text.contains("truncated"))
        XCTAssertFalse(text.contains("�"))
        XCTAssertFalse(text.contains("omitted content"))
    }

    func testSkipsBinaryLinksAndMedia() throws {
        let fixture = try TestWorkspace()
        defer { fixture.remove() }
        try fixture.write("raw", "hidden\0value")
        try fixture.write("secret", "private")
        try FileManager.default.createSymbolicLink(atPath: fixture.root.appendingPathComponent("link").path,
                                                   withDestinationPath: "secret")
        let paths = ["raw", "link", "missing"].map { fixture.root.appendingPathComponent($0).path }
        let result = try XCTUnwrap(TextAttachments.capture(paths))
        XCTAssertFalse(result.contains("hidden"))
        XCTAssertFalse(result.contains("private"))
        XCTAssertTrue(result.contains("unavailable"))
        XCTAssertNil(TextAttachments.capture(["example.pdf", "photo.png"]))
    }
}
