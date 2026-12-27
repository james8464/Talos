import Foundation
import Darwin

struct TerminalResult: Sendable {
    let output: String
    let exitCode: Int?
    let timedOut: Bool
}

enum TerminalError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let value): return value
        }
    }
}

/// A persistent interactive shell backed by a pseudo-terminal.
///
/// The shell is launched through `/usr/bin/script`, which allocates a PTY for
/// zsh. A temporary `ZDOTDIR` supplies a quiet prompt so command output can be
/// separated with sentinel markers while keeping working directory and
/// environment changes between calls.
actor TerminalSession {
    let workspace: URL
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = ""
    private var started = false
    private var closed = false
    private var busy = false
    private var pendingMarker: String?
    let profile: String?

    var isClosed: Bool { closed }
    private var startupDirectory: URL?

    init(workspace: URL, profile: String? = nil) {
        self.workspace = workspace
        self.profile = profile
    }

    func start() async throws {
        guard !started else { return }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("talos-pty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        startupDirectory = directory
        let rc = """
        PROMPT=''
        RPROMPT=''
        PROMPT_EOL_MARK=''
        unsetopt prompt_sp 2>/dev/null
        unsetopt zle 2>/dev/null
        stty -echo 2>/dev/null
        """
        try rc.write(to: directory.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)

        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        // script allocates the PTY. Sandbox zsh itself and all its children.
        let wrapper = profile.map { ["/usr/bin/sandbox-exec", "-p", $0] } ?? []
        process.arguments = ["-q", "/dev/null"] + wrapper + ["/bin/zsh", "-i"]
        process.currentDirectoryURL = workspace
        var environment = ProcessInfo.processInfo.environment
        environment["ZDOTDIR"] = directory.path
        environment["TERM"] = "dumb"
        environment["PROMPT"] = ""
        environment["PS1"] = ""
        process.environment = environment
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        started = true

        let handle = output.fileHandleForReading
        Task.detached(priority: .utility) { [weak self] in
            while true {
                let data = handle.availableData
                if data.isEmpty { break }
                await self?.append(data)
            }
            await self?.markClosed()
        }

        // Wait for the shell to source its rc file and answer a probe.
        try write("printf '__TALOS_%s__\\n' READY\n")
        for _ in 0..<80 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if buffer.contains("__TALOS_READY__") {
                buffer = ""
                return
            }
            if closed {
                throw TerminalError.message("The interactive shell exited during startup.")
            }
        }
        throw TerminalError.message("The interactive shell did not become ready.")
    }

    func run(_ command: String, timeout: Double) async throws -> TerminalResult {
        guard started, !closed else {
            throw TerminalError.message("The terminal is not running.")
        }
        if let pendingMarker, let result = extract(marker: pendingMarker) {
            self.pendingMarker = nil
            buffer = result.output + "\n" + buffer
        }
        guard !busy, pendingMarker == nil else {
            throw TerminalError.message("A terminal command is already running. Send Ctrl-C to interrupt it first.")
        }
        busy = true
        defer { busy = false }

        let marker = "__TALOS_DONE_\(UUID().uuidString)__"
        pendingMarker = marker
        buffer = ""
        // Parse the marker and command together so an interactive command
        // cannot consume the marker as its first line of user input.
        let quoted = command.replacingOccurrences(of: "'", with: "'\\''")
        do {
            try write("builtin eval '\(quoted)'; builtin printf '\\n\(marker):%s\\n' $?\n")
        } catch {
            pendingMarker = nil
            throw error
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let result = extract(marker: marker) {
                pendingMarker = nil
                return result
            }
            if closed {
                return TerminalResult(output: Self.clean(buffer), exitCode: nil, timedOut: false)
            }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                // A cancelled foreground command must not outlive its task.
                try? interrupt()
                close()
                throw error
            }
        }
        return TerminalResult(output: Self.clean(buffer), exitCode: nil, timedOut: true)
    }

    func send(_ text: String) throws {
        guard started, !closed else {
            throw TerminalError.message("The terminal is not running.")
        }
        try write(text + "\n")
    }

    func read() -> String {
        if let pendingMarker {
            if let result = extract(marker: pendingMarker) {
                self.pendingMarker = nil
                let text = result.output
                return text
            }
            // Keep the sentinel while a timed-out command is still active.
            return Self.clean(buffer)
        }
        let text = Self.clean(buffer)
        buffer = ""
        return text
    }

    func interrupt() throws {
        guard started, !closed else { return }
        try write("\u{03}")
    }

    func close() {
        defer { removeStartupDirectory() }
        guard started, !closed else { return }
        closed = true
        try? write("exit\n")
        if process.isRunning {
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [process] in
                if process.isRunning { process.terminate() }
            }
        }
    }

    private func extract(marker: String) -> TerminalResult? {
        let normalized = buffer.replacingOccurrences(of: "\r\n", with: "\n")
        guard let markerRange = normalized.range(of: marker + ":") else { return nil }
        let afterMarker = normalized[markerRange.upperBound...]
        guard let newline = afterMarker.firstIndex(of: "\n") else { return nil }
        let codeText = afterMarker[..<newline].trimmingCharacters(in: .whitespacesAndNewlines)
        var end = markerRange.lowerBound
        while end > normalized.startIndex {
            let previous = normalized.index(before: end)
            if normalized[previous] == "\n" {
                end = previous
            } else {
                break
            }
        }
        let text = String(normalized[normalized.startIndex..<end])
        let result = TerminalResult(
            output: Self.clean(text),
            exitCode: Int(codeText),
            timedOut: false
        )
        buffer = String(normalized[normalized.index(after: newline)...])
        return result
    }

    private func append(_ data: Data) {
        buffer += String(decoding: data, as: UTF8.self)
        if buffer.count > 4_000_000 {
            buffer = String(buffer.suffix(2_000_000))
        }
    }

    private func markClosed() {
        closed = true
        removeStartupDirectory()
    }

    private func removeStartupDirectory() {
        if let startupDirectory {
            try? FileManager.default.removeItem(at: startupDirectory)
            self.startupDirectory = nil
        }
    }

    private func write(_ text: String) throws {
        try input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
    }

    static func clean(_ text: String) -> String {
        var value = text
        let patterns = [
            "\u{001B}\\[[0-9;?]*[A-Za-z]",
            "\u{001B}\\][^\u{0007}]*\u{0007}",
            "\u{001B}[=>]",
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(value.startIndex..<value.endIndex, in: value)
                value = regex.stringByReplacingMatches(in: value, range: range, withTemplate: "")
            }
        }
        value = value.replacingOccurrences(of: "\r\n", with: "\n")
        value = value.replacingOccurrences(of: "\r", with: "")
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

actor TerminalManager {
    static let shared = TerminalManager()

    private var sessions: [String: TerminalSession] = [:]
    private var starting: [String: (id: UUID, profile: String?, task: Task<TerminalSession, Error>)] = [:]

    func session(for workspace: String, profile: String? = nil) async throws -> TerminalSession {
        let key = URL(fileURLWithPath: workspace).standardizedFileURL.path
        while true {
            try Task.checkCancellation()
            if let pending = starting[key] {
                if pending.profile == profile {
                    let session = try await pending.task.value
                    guard starting[key]?.id == pending.id || sessions[key] === session else { throw CancellationError() }
                    return session
                }
                await close(for: workspace)
                continue
            }
            guard let existing = sessions[key] else { break }
            let closed = await existing.isClosed
            guard sessions[key] === existing else { continue }
            if !closed && existing.profile == profile { return existing }
            sessions[key] = nil
            await existing.close()
        }
        let id = UUID()
        let task = Task {
            let session = TerminalSession(workspace: URL(fileURLWithPath: key, isDirectory: true), profile: profile)
            do { try await session.start(); try Task.checkCancellation(); return session }
            catch { await session.close(); throw error }
        }
        starting[key] = (id, profile, task)
        defer { if starting[key]?.id == id { starting[key] = nil } }
        let session = try await task.value
        guard starting[key]?.id == id else { await session.close(); throw CancellationError() }
        sessions[key] = session
        return session
    }

    func close(for workspace: String) async {
        let key = URL(fileURLWithPath: workspace).standardizedFileURL.path
        let existing = sessions.removeValue(forKey: key)
        if let pending = starting.removeValue(forKey: key) {
            pending.task.cancel()
            if let session = try? await pending.task.value { await session.close() }
        }
        await existing?.close()
    }

    func closeAll() async {
        for key in Array(starting.keys) { await close(for: key) }
        for session in sessions.values {
            await session.close()
        }
        sessions.removeAll()
    }
}
