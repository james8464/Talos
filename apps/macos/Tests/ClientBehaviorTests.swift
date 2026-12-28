import AppKit
import CoreText
import XCTest

final class ClientBehaviorTests: XCTestCase {
    private func document(_ pages: [String], in directory: URL, name: String = "item.PDF") throws -> String {
        let url = directory.appendingPathComponent(name)
        var rect = CGRect(x: 0, y: 0, width: 200, height: 100)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &rect, nil))
        for text in pages {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 12, y: 40)
            let line = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)])
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
            context.endPDFPage()
        }
        context.closePDF()
        return url.path
    }

    func testPDFTextAndImagesStayBoundToSelectedBytes() throws {
        let workspace = try TestWorkspace()
        defer { workspace.remove() }
        let path = try document(["First", "Second"], in: workspace.root)
        let manifest = ImageLoader.fingerprints([path])
        let text = try XCTUnwrap(PDFLoader.text(path: path, fingerprints: manifest))
        XCTAssertEqual(text.text, "First\n\nSecond")
        XCTAssertEqual(text.pageCount, 2)
        XCTAssertEqual(text.extractedPages, 2)
        XCTAssertFalse(text.truncated)
        let first = try XCTUnwrap(PDFLoader.text(path: path, maxPages: 1))
        XCTAssertEqual(first.text, "First")
        XCTAssertTrue(first.truncated)
        XCTAssertEqual(PDFLoader.text(path: path, maxCharacters: -1)?.text, "")
        let images = PDFLoader.pageImages(path: path, fingerprints: manifest, maxDimension: 72)
        XCTAssertEqual(images.map(\.path), [path + "#page=1", path + "#page=2"])
        for image in images {
            XCTAssertEqual(image.mediaType, "image/png")
            let bytes = try XCTUnwrap(Data(base64Encoded: image.base64))
            let raster = try XCTUnwrap(NSBitmapImageRep(data: bytes))
            XCTAssertEqual(raster.pixelsWide, 72)
            XCTAssertEqual(raster.pixelsHigh, 36)
        }
        XCTAssertTrue(PDFLoader.pageImages(path: path, maxDimension: .nan).isEmpty)
        XCTAssertTrue(PDFLoader.pageImages(path: path, maxBytes: 10).isEmpty)
        _ = try document(["Different"], in: workspace.root)
        XCTAssertNil(PDFLoader.text(path: path, fingerprints: manifest))
        XCTAssertTrue(PDFLoader.pageImages(path: path, fingerprints: manifest).isEmpty)
        XCTAssertEqual(PDFLoader.extractedText(paths: [path], fingerprints: manifest), "")
    }

    func testPDFPromptSectionsRespectTextBudgetAndScannedPages() throws {
        let workspace = try TestWorkspace()
        defer { workspace.remove() }
        let path = try document(["Example"], in: workspace.root)
        let scan = try document([""], in: workspace.root, name: "scan.pdf")
        XCTAssertEqual(PDFLoader.extractedText(paths: ["a.txt", path, scan], maxCharacters: 4),
                       "[item.PDF, 1 page(s)]\nExam\n… PDF text truncated …")
        XCTAssertEqual(PDFLoader.extractedText(paths: [scan, path], maxCharacters: 2),
                       "[scan.pdf: no selectable text on 1 page(s)]")
        XCTAssertEqual(PDFLoader.extractedText(paths: [scan, path]),
                       "[scan.pdf: no selectable text on 1 page(s)]\n\n[item.PDF, 1 page(s)]\nExample")
        XCTAssertFalse(PDFLoader.isPDF(path: "noextension"))
        XCTAssertNil(PDFLoader.text(path: "file.txt"))
        XCTAssertTrue(PDFLoader.pageImages(path: "file.txt").isEmpty)
    }

    @MainActor
    func testChronicleSuggestionLifecycleSurvivesRelaunch() throws {
        let workspace = try TestWorkspace()
        defer { workspace.remove() }
        let folder = workspace.root.appendingPathComponent("nested")
        let store = ChronicleStore(baseDirectory: folder)
        store.record(.prompt, summary: "  \n", generateSuggestions: true)
        XCTAssertTrue(store.events.isEmpty)
        let id = UUID()
        store.record(.prompt, summary: "  " + String(repeating: "x", count: 300), sessionID: id, generateSuggestions: false)
        XCTAssertEqual(store.events.first?.summary.count, 240)
        for kind in [ChronicleEventKind.toolFailed, .runFailed, .runCompleted, .runCompleted, .filesChanged] {
            store.record(kind, summary: kind.title, generateSuggestions: false)
        }
        XCTAssertTrue(store.activeSuggestions.isEmpty)
        store.generateSuggestions()
        XCTAssertEqual(Set(store.activeSuggestions.map(\.action)), [.retry, .openMemory, .reviewChanges])
        let retry = try XCTUnwrap(store.activeSuggestions.first { $0.action == .retry })
        let changes = try XCTUnwrap(store.activeSuggestions.first { $0.action == .reviewChanges })
        store.dismiss(retry)
        store.markActedOn(changes)
        store.record(.filesChanged, summary: "More changes", generateSuggestions: true)
        let loaded = ChronicleStore(baseDirectory: folder)
        XCTAssertEqual(loaded.events.last?.sessionID, id)
        XCTAssertEqual(loaded.activeSuggestions.map(\.action), [.openMemory])
        XCTAssertEqual(loaded.suggestions.filter(\.dismissed).map(\.id), [retry.id])
        XCTAssertEqual(loaded.suggestions.filter(\.actedOn).map(\.id), [changes.id])
        loaded.clearSuggestions()
        loaded.dismiss(changes)
        loaded.markActedOn(retry)
        loaded.clearHistory()
        let reset = ChronicleStore(baseDirectory: folder)
        XCTAssertTrue(reset.events.isEmpty)
        XCTAssertTrue(reset.suggestions.isEmpty)
        XCTAssertEqual(Set(ChronicleEventKind.allCases.map(\.symbol)).count, ChronicleEventKind.allCases.count)
        XCTAssertTrue(ChronicleEventKind.allCases.allSatisfy { !$0.title.isEmpty })
        XCTAssertTrue(ChronicleAction.allCases.allSatisfy { !$0.title.isEmpty })
    }

    @MainActor
    func testChronicleRetentionAndSuggestionWindow() throws {
        let workspace = try TestWorkspace()
        defer { workspace.remove() }
        let old = Date().addingTimeInterval(-8_000)
        var events = (0...500).map { ChronicleEvent(date: old, kind: .runFailed, summary: String($0)) }
        events[0].date = Date().addingTimeInterval(3600)
        events[1].date = Date()
        try JSONEncoder().encode(events).write(to: workspace.root.appendingPathComponent("chronicle-events.json"))
        let expired = AmbientSuggestion(title: "Review recent failures", detail: "", action: .retry, createdAt: old, dismissed: true)
        try JSONEncoder().encode([expired]).write(to: workspace.root.appendingPathComponent("chronicle-suggestions.json"))
        let store = ChronicleStore(baseDirectory: workspace.root)
        store.generateSuggestions()
        XCTAssertTrue(store.activeSuggestions.isEmpty)
        XCTAssertEqual(store.events.count, 500)
        store.record(.toolFailed, summary: "new", generateSuggestions: true)
        XCTAssertEqual(store.suggestions.count, 1)
        XCTAssertEqual(store.activeSuggestions.first?.action, .retry)
        XCTAssertNotEqual(store.suggestions.first?.id, expired.id)
        XCTAssertEqual(store.events.last?.summary, "498")
    }

    @MainActor
    func testUnreadableChronicleFilesRequireExplicitReset() throws {
        let workspace = try TestWorkspace()
        defer { workspace.remove() }
        let files = ["chronicle-events.json", "chronicle-suggestions.json"]
        for path in files { try workspace.write(path, "unrecognized") }
        let store = ChronicleStore(baseDirectory: workspace.root)
        XCTAssertTrue(store.historyUnavailable && store.suggestionsUnavailable)
        store.record(.filesChanged, summary: "test", generateSuggestions: true)
        for path in files {
            XCTAssertEqual(try String(contentsOf: workspace.root.appendingPathComponent(path)), "unrecognized")
        }
        store.clearHistory()
        store.record(.filesChanged, summary: "test", generateSuggestions: true)
        XCTAssertEqual(store.events.count, 1)
        XCTAssertTrue(store.suggestionsUnavailable)
        XCTAssertTrue(store.activeSuggestions.isEmpty)
        store.clearSuggestions()
        store.generateSuggestions()
        XCTAssertEqual(store.activeSuggestions.count, 1)
        try FileManager.default.removeItem(at: workspace.root)
        try Data().write(to: workspace.root)
        store.record(.prompt, summary: "unsaved", generateSuggestions: false)
        store.dismiss(try XCTUnwrap(store.activeSuggestions.first))
        XCTAssertTrue(store.historyUnavailable && store.suggestionsUnavailable)
        XCTAssertEqual(store.events.count, 1)
        XCTAssertEqual(store.activeSuggestions.count, 1)
    }
}
