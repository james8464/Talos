@testable import Talos
import AppKit
import ApplicationServices
import TalosToolParser

private struct Failure: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

/// A separate process receives real keyboard events. Its paste command reads
/// only a unique test pasteboard, and its image contains only its own NSView.
@MainActor
private final class Editor: NSTextView {
    override func paste(_: Any?) {
        // Simulate an editor handling the queued shortcut after the caller
        // cancels. Restoring the previous pasteboard immediately is unsafe.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(360)) {
            self.readFixturePasteboard()
        }
    }

    private func readFixturePasteboard() {
        guard let identifier = Bundle.main.bundleIdentifier else { return }
        let board = NSPasteboard(name: .init(identifier))
        _ = readSelection(from: board, type: .string)
        guard let bitmap = bitmapImageRepForCachingDisplay(in: bounds) else { return }
        cacheDisplay(in: bounds, to: bitmap)
        let file = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("editor.png")
        try? bitmap.representation(using: .png, properties: [:])?.write(to: file, options: .atomic)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.keyCode == 9, event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        paste(nil)
        return true
    }
}

@main
@MainActor
private struct DesktopSmoke {
    static func main() {
        if CommandLine.arguments.last == "--editor" {
            launchEditor()
            return
        }
        guard ToolPermission.accessibility, CGPreflightPostEventAccess() else {
            print("SKIP desktop smoke requires existing Accessibility and event-posting permissions.")
            exit(77)
        }
        guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--live" else {
            print("PASS permission preflight. Live input skipped. Run with --live to exercise the fixture.")
            return
        }
        // NSWorkspace refreshes foreground applications on the AppKit run loop.
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task {
            do {
                try await checkEditor(identifier: CommandLine.arguments[2])
                exit(0)
            } catch let failure as Failure {
                print("FAIL " + failure.reason)
                exit(1)
            } catch {
                print("FAIL fixture launch or communication error (\((error as NSError).code))")
                exit(1)
            }
        }
        app.run()
    }

    static func launchEditor() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Talos desktop check"
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let text = Editor(frame: NSRect(x: 10, y: 10, width: 380, height: 80))
        text.isRichText = false
        window.contentView?.addSubview(text)
        window.center()
        DispatchQueue.main.async {
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(text)
            app.activate()
        }
        // A crashed test runner must not leave a window alive.
        Timer.scheduledTimer(withTimeInterval: 40, repeats: false) { _ in exit(1) }
        withExtendedLifetime(window) { app.run() }
    }

    static func wait(_ reason: String, timeoutAfter: Duration = .seconds(3), until ready: () -> Bool) async throws {
        let timeout = ContinuousClock.now + timeoutAfter
        while !ready() {
            guard ContinuousClock.now < timeout else { throw Failure(reason) }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    static func checkEditor(identifier: String) async throws {
        let home = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let bundle = home.appendingPathComponent("Fixture.app")
        guard identifier.hasPrefix("app.talos.desktopfixture."),
              Bundle(url: bundle)?.bundleIdentifier == identifier else { throw Failure("Missing isolated fixture") }
        let board = NSPasteboard(name: .init(identifier))
        defer { board.releaseGlobally() }
        let binary = NSPasteboard.PasteboardType("app.talos.test-bytes")
        let data = Data([0, 1, 255])
        let otherData = Data([3, 2, 1])
        let first = NSPasteboardItem()
        let second = NSPasteboardItem()
        board.clearContents()
        guard first.setString("preserve me", forType: .string), first.setData(data, forType: binary),
              second.setData(otherData, forType: binary), board.writeObjects([first, second]) else {
            throw Failure("Could not prepare named pasteboard")
        }
        func originalRestored() -> Bool {
            guard let items = board.pasteboardItems, items.count == 2 else { return false }
            return items[0].string(forType: .string) == "preserve me"
                && items[0].data(forType: binary) == data && items[1].data(forType: binary) == otherData
        }
        let workspace = NSWorkspace.shared
        let previous = workspace.frontmostApplication
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = ["--editor"]
        configuration.environment = ProcessInfo.processInfo.environment
        configuration.activates = true
        configuration.addsToRecentItems = false
        configuration.createsNewApplicationInstance = true
        configuration.promptsUserIfNeeded = false
        let editor = try await workspace.openApplication(at: bundle, configuration: configuration)
        guard editor.bundleIdentifier == identifier,
              editor.bundleURL?.standardizedFileURL.path == bundle.standardizedFileURL.path else {
            throw Failure("Unexpected editor identity")
        }
        let pid = editor.processIdentifier
        func foreground() -> Bool {
            !editor.isTerminated && workspace.frontmostApplication?.processIdentifier == pid
        }
        defer {
            ComputerActivityController.shared.hide()
            if foreground(), let previous, !previous.isTerminated { _ = previous.activate() }
            if !editor.isTerminated { _ = editor.terminate() }
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        // AppKit may only expose a focused text area after activation.
        // Wait for launch before asking the original foreground app to yield.
        try await wait("Editor did not launch", timeoutAfter: .seconds(10)) {
            editor.isFinishedLaunching || editor.isTerminated
        }
        guard !editor.isTerminated else { throw Failure("Editor exited during startup") }
        if !foreground(), let previous, workspace.frontmostApplication?.processIdentifier == previous.processIdentifier {
            _ = try await editor.activateAndConfirmForeground(reopenIfNeeded: true, onlyFrom: previous.processIdentifier)
        }
        try await wait("Editor process did not receive focus") { foreground() || editor.isTerminated }
        guard !editor.isTerminated else { throw Failure("Editor terminated while launching") }
        try await wait("Editor has no AX focus", timeoutAfter: .seconds(8)) {
            foreground() && attribute(app, kAXFocusedUIElementAttribute) != nil
        }
        guard let raw = attribute(app, kAXFocusedUIElementAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw Failure("Missing accessible editor") }
        let field = raw as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(field, &owner) == .success, owner == pid,
              attribute(field, kAXRoleAttribute) as? String == kAXTextAreaRole else {
            throw Failure("Wrong focused element")
        }
        let tool = ToolRunner(context: ToolContext(
            workspace: home.path, sandbox: .fullAccess, network: false, enabledShell: false,
            enabledFileEdits: false, enabledComputerUse: true, enabledWeb: false,
            enabledBrowser: false, enabledPlan: false, skills: [], mcpTools: []
        ), inputPasteboardName: board.name)
        let marker = "Fixture Δ 🥕"
        func call(_ action: String, target: String) -> ToolCall {
            var args: [String: ToolValue] = ["action": .string(action), "expected_app": .string(target)]
            if action == "type" { args["text"] = .string(marker) }
            if action == "key" { args["key"] = .string("space") }
            return ToolCall(name: "computer", arguments: args)
        }
        let type = call("type", target: identifier)
        let key = call("key", target: identifier)
        let inspect = call("frontmost_app", target: identifier)
        guard foreground(), let focus = DesktopApprovalFocus.capture(for: type),
              focus.processID == pid, focus.launchDate == editor.launchDate,
              ToolRunner.requiresApproval(type), ToolRunner.requiresApproval(key),
              !ToolRunner.requiresApproval(inspect) else { throw Failure("Approval targeting failed") }

        let wrong = call("key", target: identifier + ".other")
        let stale = DesktopApprovalFocus(processID: pid, launchDate: .distantPast)
        let rejected = await tool.run(wrong, desktopApprovalFocus: focus)
        let expired = await tool.run(key, desktopApprovalFocus: stale)
        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await tool.run(type, desktopApprovalFocus: focus)
        }.value
        guard rejected.status == .failed, expired.status == .failed, cancelled.status == .failed,
              cancelled.output.contains("cancelled"), attribute(field, kAXValueAttribute) as? String == "" else {
            throw Failure("Rejected input changed the editor")
        }
        print("PASS wrong target, stale launch and cancellation leave the field empty")

        guard foreground() else { throw Failure("Focus lost before typing") }
        let typed = await tool.run(type, desktopApprovalFocus: focus)
        guard typed.status == .succeeded else { throw Failure("Typing rejected. " + typed.output) }
        try await wait("AX did not confirm the pasted text") { attribute(field, kAXValueAttribute) as? String == marker }
        guard foreground(), originalRestored() else {
            throw Failure("Focus or private pasteboard restoration failed")
        }
        let pressed = await tool.run(key, desktopApprovalFocus: focus)
        guard pressed.status == .succeeded else { throw Failure("Key rejected. " + pressed.output) }
        try await wait("AX did not confirm the appended space") {
            attribute(field, kAXValueAttribute) as? String == marker + " "
        }
        guard foreground() else { throw Failure("Focus lost after typing") }
        let observed = await tool.run(inspect)
        var evidence = RunEvidence()
        evidence.record(type, status: typed.status)
        evidence.record(key, status: pressed.status)
        evidence.record(inspect, status: observed.status)
        guard observed.status == .succeeded, observed.output.contains(identifier),
              evidence.pending == [.desktop], evidence.observations == 1 else {
            throw Failure("A foreground check alone cannot verify changed UI")
        }
        print("PASS PID-directed typing and shortcut, AX readback, clipboard restoration and evidence rules")
        try checkCoordinates(field: field, file: home.appendingPathComponent("editor.png"))

        func dispatchPaste(before expected: String) async throws -> Task<ToolResult, Never> {
            guard foreground(), attribute(field, kAXValueAttribute) as? String == expected else {
                throw Failure("Unexpected editor focus or input before delayed paste")
            }
            let baseline = board.changeCount
            let pending = Task { await tool.run(type, desktopApprovalFocus: focus) }
            do {
                // The runner mutates the board and posts the shortcut in one
                // MainActor turn. Reading promised data here would consume it.
                try await wait("Delayed paste was never dispatched") { board.changeCount != baseline }
                guard foreground(), attribute(field, kAXValueAttribute) as? String == expected else {
                    throw Failure("Lost focus or missed the delayed paste window")
                }
                return pending
            } catch {
                pending.cancel()
                throw error
            }
        }

        let pending = try await dispatchPaste(before: marker + " ")
        defer { pending.cancel() }
        pending.cancel()
        let stopped = await pending.value
        guard stopped.status == .failed, stopped.output.contains("after paste was dispatched") else {
            throw Failure("Cancellation did not report the already dispatched paste")
        }
        let afterCancellation = marker + " " + marker
        try await wait("A cancelled paste exposed the old clipboard") {
            attribute(field, kAXValueAttribute) as? String == afterCancellation
        }
        guard foreground(), originalRestored() else {
            throw Failure("A cancelled paste failed to restore the private pasteboard")
        }
        print("PASS cancellation after dispatch preserves delayed input and restores the clipboard")

        let active = try await dispatchPaste(before: afterCancellation)
        defer { active.cancel() }
        let overlap = await tool.run(type, desktopApprovalFocus: focus)
        guard overlap.status == .failed else { throw Failure("Overlapping paste was accepted") }
        let completed = await active.value
        let afterOverlap = afterCancellation + marker
        try await wait("Overlapping requests changed the pending input") {
            attribute(field, kAXValueAttribute) as? String == afterOverlap
        }
        guard completed.status == .succeeded, foreground(), originalRestored() else {
            throw Failure("Overlap affected the first paste or its clipboard restoration")
        }
        print("PASS concurrent paste rejected and multiple items and representations restored")

        // Simulate a new copy only on the per-run board. The already posted
        // shortcut reaches the editor after this synthetic change of ownership.
        let changed = try await dispatchPaste(before: afterOverlap)
        defer { changed.cancel() }
        let replacement = "fresh fixture copy"
        board.clearContents()
        guard board.setString(replacement, forType: .string), board.setData(otherData, forType: binary) else {
            throw Failure("Could not replace fixture pasteboard contents")
        }
        let replacementChange = board.changeCount
        let interrupted = await changed.value
        guard interrupted.status == .failed else { throw Failure("Replaced paste incorrectly reported success") }
        try await wait("The delayed editor did not see the replacement copy") {
            attribute(field, kAXValueAttribute) as? String == afterOverlap + replacement
        }
        guard foreground(), board.changeCount == replacementChange, board.string(forType: .string) == replacement,
              board.data(forType: binary) == otherData else {
            throw Failure("A newer clipboard was overwritten")
        }
        print("PASS delayed paste leaves a newer private clipboard untouched")
    }

    static func checkCoordinates(field: AXUIElement, file: URL) throws {
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position = attribute(field, kAXPositionAttribute),
              let extent = attribute(field, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(extent as! AXValue, .cgSize, &size),
              let bitmap = NSBitmapImageRep(data: try Data(contentsOf: file)) else {
            throw Failure("Missing editor image or frame")
        }
        let frame = CGRect(origin: origin, size: size)
        guard let display = NSScreen.screens.compactMap({ ComputerActivityController.bounds(for: $0) })
            .first(where: { $0.contains(frame) }) else { throw Failure("Editor lies outside a single display") }
        let pixels = CGSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
        let activity = ComputerActivityController.shared
        let capture = activity.registerCapture(displayBounds: display, bounds: frame, pixels: pixels)
        let center = CGPoint(x: pixels.width / 2, y: pixels.height / 2)
        guard activity.desktopPoint(for: center, captureID: capture) == CGPoint(x: frame.midX, y: frame.midY),
              activity.desktopPoint(for: CGPoint(x: pixels.width, y: 0), captureID: capture) == nil,
              activity.desktopPoint(for: center, captureID: UUID()) == nil else {
            throw Failure("Editor snapshot coordinates or capture identity invalid")
        }
        print("PASS private editor image maps to AX coordinates, invalid pixels and unknown captures rejected")
    }
}
