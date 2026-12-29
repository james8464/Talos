import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import Vision

struct BrowserElement {
    let index: Int
    let role: String
    let label: String
    let value: String
    let frame: CGRect
    let element: AXUIElement

    /// Accessibility frames come from another process. Preserve off-screen
    /// coordinates, but report unknown positions without trapping on conversion.
    static func positionDescription(_ point: CGPoint) -> String {
        guard let x = Int(exactly: point.x.rounded(.towardZero)),
              let y = Int(exactly: point.y.rounded(.towardZero)) else { return "unknown" }
        return "\(x),\(y)"
    }
}

/// Vision may block inside the system model compiler, even after cancellation.
/// Stop waiting for it without starting another worker until it actually exits.
@MainActor
final class BrowserTextRecognition {
    static let shared = BrowserTextRecognition()
    private(set) var inFlight = false

    func read(timeout: Duration = .seconds(10),
              operation: @escaping @Sendable () async -> String) async -> String {
        guard !Task.isCancelled else { return "OCR cancelled." }
        guard !inFlight else { return "OCR skipped while a previous request is still running." }
        inFlight = true
        let (responses, output) = AsyncStream.makeStream(of: String.self)
        let worker = Task.detached(priority: .userInitiated, operation: operation)
        Task { [weak self] in
            let text = await worker.value
            self?.inFlight = false
            output.yield(text)
            output.finish()
        }
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            output.finish()
        }
        defer {
            timer.cancel()
            worker.cancel()
        }
        for await text in responses { return text }
        return Task.isCancelled ? "OCR cancelled." : "OCR timed out. The screenshot is available."
    }
}

@MainActor
final class BrowserController {
    static let shared = BrowserController(applications: {
        BrowserController.browserBundleIDs.flatMap {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0)
        }
    })

    private let runningBrowsers: () -> [NSRunningApplication]
    private let inputPasteboardName: NSPasteboard.Name?

    // A cooperating application can be targeted without enumerating other
    // browsers or using the system clipboard. Neither option is a tool argument.
    init(applications: @escaping () -> [NSRunningApplication], inputPasteboardName: NSPasteboard.Name? = nil) {
        runningBrowsers = applications
        self.inputPasteboardName = inputPasteboardName
    }

    private var elements: [BrowserElement] = []
    private var ownerPID: pid_t = 0
    private var ownerName = "Browser"
    private var snapshotWindow: AXUIElement?
    private var snapshotURL = ""
    private var snapshotID: UUID?

    func read(query: String? = nil, offset: Int = 0, expectedURL: String? = nil) -> ToolResult {
        elements = []
        snapshotID = nil
        guard ToolPermission.accessibility else {
            return .fail("Accessibility is not enabled for Talos.")
        }
        guard let (app, window) = browserWindow() else {
            return .fail("No Safari or Chrome window is available.")
        }
        guard let document = webArea(in: window) else {
            return .fail("The browser did not expose a page. Wait for it to load, then read it again.")
        }
        let url = urlAttribute(document) ?? urlAttribute(window)
        if let expectedURL, !Self.matchesPage(url, expected: expectedURL) {
            return .fail("The current page does not match expected_url. Open the intended page and read it again.")
        }
        ownerPID = app.processIdentifier
        ownerName = app.localizedName ?? "Browser"
        let id = UUID()
        snapshotID = id
        snapshotWindow = window

        let title = attribute(window, kAXTitleAttribute) as? String ?? ""
        let filter = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let offset = max(0, offset)
        let pageSize = 24
        let excerptBudget = 1_800
        var excerpt = ""
        var matching = 0

        walk(document) { element, role in
            if matching > offset, matching - offset > pageSize,
               !filter.isEmpty || excerpt.count >= excerptBudget, url != nil {
                return false
            }

            let isControl = Self.interactiveRoles.contains(role)
            let wantsText = filter.isEmpty && excerpt.count < excerptBudget
                && Self.textRoles.contains(role)
            guard isControl || wantsText else { return true }
            let (label, value) = labelAndValue(of: element)
            guard !label.isEmpty else { return true }
            if wantsText {
                if !excerpt.isEmpty { excerpt += "\n" }
                excerpt += label.prefix(min(180, max(0, excerptBudget - excerpt.count)))
            }
            if isControl, filter.isEmpty || label.localizedStandardContains(filter) {
                defer { matching += 1 }
                guard matching >= offset, elements.count < pageSize else { return true }
                elements.append(BrowserElement(
                    index: elements.count,
                    role: role.replacingOccurrences(of: "AX", with: ""),
                    label: String(label.prefix(100)),
                    value: String(value.prefix(48)),
                    frame: frame(of: element) ?? .zero,
                    element: element
                ))
            }
            return true
        }

        snapshotURL = url ?? ""
        let elementLines = elements.map {
            "[\($0.index)] \($0.role) \"\($0.label)\" value=\"\($0.value)\" @ \(BrowserElement.positionDescription($0.frame.origin))"
        }.joined(separator: "\n")

        let next = offset + elements.count
        let pagination = next < matching ? "\nMore matches available. Call read with offset=\(next) and the same query." : ""
        let textSection = excerpt.isEmpty ? "" : "\n\nPage text excerpt:\n" + excerpt
        return .ok("""
        Browser: \(ownerName)
        URL: \(url ?? "unknown")
        Title: \(title)

        Snapshot: \(id.uuidString). Use snapshot_id when targeting an index. Read again after navigation.
        Interactive elements (\(elements.count) shown):
        \(elementLines.isEmpty ? "No matching controls on this page of results." : elementLines)\(pagination)\(textSection)
        """)
    }

    /// Indices are local to one filtered page of browser controls. A change
    /// in window, URL or accessibility label invalidates a target even when
    /// the caller supplies the last snapshot ID. Recheck after each suspension
    /// before clicking, focusing a field or dispatching a paste.
    private func checkedElement(index: Int, snapshot: String?) -> BrowserElement? {
        guard ToolPermission.accessibility, elements.indices.contains(index), let id = snapshotID,
              snapshot == nil || snapshot.flatMap(UUID.init(uuidString:)) == id,
              let expectedWindow = snapshotWindow, let (app, window) = browserWindow(),
              app.processIdentifier == ownerPID, CFEqual(window, expectedWindow),
              documentURL(window) ?? "" == snapshotURL else { return nil }
        let entry = elements[index]
        let currentRole = (attribute(entry.element, kAXRoleAttribute) as? String)?
            .replacingOccurrences(of: "AX", with: "")
        guard currentRole == entry.role, String(labelAndValue(of: entry.element).0.prefix(100)) == entry.label,
              (attribute(entry.element, kAXEnabledAttribute) as? Bool) != false else { return nil }
        return entry
    }

    func click(index: Int, snapshot: String? = nil) -> ToolResult {
        guard let entry = checkedElement(index: index, snapshot: snapshot) else {
            return .fail("The browser element or snapshot is stale. Read the current page first.")
        }
        let result = AXUIElementPerformAction(entry.element, kAXPressAction as CFString)
        if result == .success {
            return .ok("Clicked [\(index)] \(entry.label).")
        }
        return .fail("The browser did not expose a press action for [\(index)]. Use a screenshot and computer click coordinates.")
    }

    func type(index: Int, text: String, snapshot: String? = nil) async -> ToolResult {
        guard let entry = checkedElement(index: index, snapshot: snapshot),
              ["TextField", "TextArea", "SearchField", "ComboBox"].contains(entry.role) else {
            return .fail("Read the current browser page and choose an editable element.")
        }
        let element = entry.element
        let browserPID = ownerPID
        let snapshot = snapshotID?.uuidString
        let originalValue = attribute(element, kAXValueAttribute) as? String
        if originalValue != text {
            _ = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
        }
        if (attribute(element, kAXValueAttribute) as? String) == text {
            return .ok("Filled [\(index)] \(entry.label).")
        }

        guard let browser = NSRunningApplication(processIdentifier: browserPID) else {
            return .fail("The browser closed before text could be entered.")
        }
        do {
            guard try await browser.activateAndConfirmForeground() else {
                return .fail("The browser did not become frontmost. Activate it and read the page again.")
            }
        } catch {
            return .fail("Typing cancelled before paste was dispatched.")
        }
        guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == browserPID,
              checkedElement(index: index, snapshot: snapshot) != nil,
              AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success,
              (attribute(element, kAXFocusedAttribute) as? Bool) == true else {
            return .fail("The selected field could not be focused. Activate the browser and read the page again.")
        }
        let board = inputPasteboardName.map { NSPasteboard(name: $0) } ?? .general
        let sent = await DesktopPaste.send(text, on: board) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == browserPID,
                  checkedElement(index: index, snapshot: snapshot) != nil,
                  (attribute(element, kAXFocusedAttribute) as? Bool) == true else { return false }
            return postKey(0, flags: .maskCommand, to: browserPID) && postKey(9, flags: .maskCommand, to: browserPID)
        }
        guard sent.status == .succeeded else { return sent }
        for _ in 0..<10 {
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return .fail("Typing cancelled after paste was dispatched. Check the browser state.") }
            if (attribute(element, kAXValueAttribute) as? String) == text {
                return .ok("Filled [\(index)] \(entry.label).")
            }
        }
        return .fail("Could not verify the value after typing. Read the current browser page before trying again.")
    }

    func navigate(to url: URL) async -> ToolResult {
        snapshotID = nil
        elements = []
        guard let (app, _) = browserWindow() else {
            return .fail("No Safari or Chrome window is available.")
        }
        guard let appURL = app.bundleURL else {
            return .fail("Could not locate the selected browser bundle.")
        }
        do {
            let configuration = NSWorkspace.OpenConfiguration()
            let opened = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration)
            return .ok("Requested navigation in \(opened.localizedName ?? "the browser"). Use browser read to verify the page.")
        } catch {
            return .fail("Navigation failed: \(error.localizedDescription)")
        }
    }

    func screenshot(capture: (CGRect, URL) async -> ToolResult?) async -> ToolResult {
        guard ToolPermission.screenRecording else {
            return .fail("Screen Recording is not enabled for Talos.")
        }
        guard let (app, window) = browserWindow(), app.isActive else {
            return .fail("Activate the browser before capturing its window.")
        }
        guard let frame = frame(of: window), !frame.isEmpty else {
            return .fail("Could not read the browser window bounds.")
        }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("talos-browser-\(UUID().uuidString).png")
        if let failure = await capture(frame, path) { return failure }
        let ocr = await BrowserTextRecognition.shared.read { Self.recognizeText(at: path) }
        return .ok("Browser screenshot saved to \(path.path).\n\nPage text from screenshot:\n\(ocr)", attachment: path.path)
    }

    nonisolated static let browserBundleIDs = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "org.chromium.Chromium",
        "company.thebrowser.Browser",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
    ]

    func isRunning() -> Bool {
        !runningBrowsers().isEmpty
    }

    private func browserWindow() -> (NSRunningApplication, AXUIElement)? {
        let front = NSWorkspace.shared.frontmostApplication
        let browsers = runningBrowsers()
        guard !browsers.isEmpty else { return nil }
        var ordered = browsers
        if let index = ordered.firstIndex(where: { $0.processIdentifier == front?.processIdentifier || $0.isActive }),
           index != ordered.startIndex {
            ordered.insert(ordered.remove(at: index), at: ordered.startIndex)
        }
        for app in ordered {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            var focused: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focused) == .success,
               let focused {
                return (app, unsafeBitCast(focused, to: AXUIElement.self))
            }
            if let window = (attribute(axApp, kAXWindowsAttribute) as? [AXUIElement])?.first {
                return (app, window)
            }
        }
        return nil
    }

    nonisolated static func matchesPage(_ actual: String?, expected: String) -> Bool {
        guard let actual, let currentURL = URL(string: actual), let expectedURL = URL(string: expected),
              currentURL.scheme != nil, expectedURL.scheme != nil else { return false }
        if currentURL.isFileURL, expectedURL.isFileURL {
            return currentURL.resolvingSymlinksInPath().standardizedFileURL.path
                == expectedURL.resolvingSymlinksInPath().standardizedFileURL.path
                && currentURL.query == expectedURL.query && currentURL.fragment == expectedURL.fragment
        }
        return currentURL == expectedURL
    }

    private func documentURL(_ element: AXUIElement) -> String? {
        webArea(in: element).flatMap(urlAttribute) ?? urlAttribute(element)
    }

    private func webArea(in window: AXUIElement) -> AXUIElement? {
        var found: AXUIElement?
        walk(window) { node, role in
            if role == "AXWebArea" { found = node }
            return found == nil
        }
        return found
    }

    private func urlAttribute(_ element: AXUIElement) -> String? {
        for key in [kAXDocumentAttribute, "AXURL"] {
            let raw = attribute(element, key)
            if let value = raw as? String, !value.isEmpty { return value }
            if let value = raw as? URL, !value.absoluteString.isEmpty { return value.absoluteString }
            if let value = raw as? NSURL, !(value.absoluteString ?? "").isEmpty { return value.absoluteString }
        }
        return nil
    }

    private static let textRoles: Set<String> = ["AXStaticText", "AXHeading", "AXParagraph"]
    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField",
        "AXComboBox", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXMenuItem",
    ]
    private static let labelKeys = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, "AXPlaceholderValue"]

    private func labelAndValue(of element: AXUIElement) -> (String, String) {
        var raw: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, Self.labelKeys as CFArray, [], &raw)
        let values: [Any]
        if status == .success, let result = raw as? [Any], result.count == Self.labelKeys.count {
            values = result
        } else {
            values = Self.labelKeys.map { attribute(element, $0) ?? NSNull() }
        }
        let label = values.lazy.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        return (label, values[2] as? String ?? "")
    }

    private func walk(_ root: AXUIElement, visit: (AXUIElement, String) -> Bool) {
        var visited = 0
        func descend(_ element: AXUIElement, depth: Int) -> Bool {
            if visited >= 7_000 { return false }
            guard depth < 32 else { return true }
            visited += 1
            let role = attribute(element, kAXRoleAttribute) as? String ?? ""
            guard visit(element, role) else { return false }
            for child in children(of: element) {
                if !descend(child, depth: depth + 1) { return false }
            }
            return true
        }
        _ = descend(root, depth: 0)
    }

    private func children(of element: AXUIElement) -> [AXUIElement] {
        (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        guard let positionRaw = attribute(element, kAXPositionAttribute),
              let sizeRaw = attribute(element, kAXSizeAttribute),
              CFGetTypeID(positionRaw) == AXValueGetTypeID(),
              CFGetTypeID(sizeRaw) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        let position = unsafeBitCast(positionRaw, to: AXValue.self)
        let sizeValue = unsafeBitCast(sizeRaw, to: AXValue.self)
        guard AXValueGetValue(position, .cgPoint, &point),
              AXValueGetValue(sizeValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    private func postKey(_ code: CGKeyCode, flags: CGEventFlags, to pid: pid_t) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false),
              !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
        down.flags = flags
        up.flags = flags
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    private nonisolated static func recognizeText(at url: URL) -> String {
        let request = VNRecognizeTextRequest()
        // Start with interactive recognition. Compiling the accurate model can
        // exceed the entire screenshot deadline, even on short lines of text.
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(url: url, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return "OCR failed: \(error.localizedDescription)"
        }
        let lines = request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
        let text = lines.joined(separator: "\n")
        return text.count > 12_000 ? String(text.prefix(12_000)) + "\n…" : text
    }
}
