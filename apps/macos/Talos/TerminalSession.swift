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
    // A persistent shell retains its original working directory if the folder
    // is moved and another checkout appears at the same path.
    private struct DirectoryIdentity: Equatable, Sendable {
        let path: String
        let device: dev_t
        let inode: ino_t

        init?(_ url: URL) {
            var info = stat()
            guard let path = WorkspacePath.physicalPath(url), lstat(path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFDIR else { return nil }
            self.path = path
            device = info.st_dev
            inode = info.st_ino
        }
    }

    let workspace: URL
    private let identity: DirectoryIdentity?
    nonisolated var workspaceIsCurrent: Bool {
        guard let identity else { return false }
        return identity == DirectoryIdentity(workspace)
    }
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    // PTY reads can split a UTF-8 sequence. Decode once a result is framed.
    private var buffer = Data()
    private var started = false
    private var closed = false
    private var busy = false
    private var pendingMarker: String?
    let profile: String?

    var isClosed: Bool { closed }
    private var startupDirectory: URL?

    init(workspace: URL, profile: String? = nil) {
        self.workspace = workspace
        identity = DirectoryIdentity(workspace)
        self.profile = profile
    }

    private func checkWorkspace() throws {
        try Task.checkCancellation()
        guard !closed else { throw TerminalError.message("The terminal is not running.") }
        guard workspaceIsCurrent else {
            close()
            throw TerminalError.message("The terminal's project folder changed. Open a new terminal.")
        }
    }

    func start() async throws {
        try checkWorkspace()
        guard !started else { return }
        var ready = false
        defer { if !ready { close() } }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("talos-pty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        startupDirectory = directory
        let rc = """
        PROMPT=''
        RPROMPT=''
        PROMPT2=''
        PROMPT_EOL_MARK=''
        unsetopt prompt_sp 2>/dev/null
        unsetopt zle 2>/dev/null
        stty -echo 2>/dev/null
        # Ctrl-C skips commands following eval. Emit the status on return to
        # the prompt, including an interrupted foreground process (exit 130).
        function __talos_finish {
            local code=$?
            if [[ -n "${__talos_marker:-}" ]]; then
                builtin printf '\\n%s:%s\\n' "$__talos_marker" "$code"
                unset __talos_marker
            fi
        }
        precmd_functions+=(__talos_finish)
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
            if buffer.range(of: Data("__TALOS_READY__".utf8)) != nil {
                try checkWorkspace()
                buffer.removeAll()
                ready = true
                return
            }
            if closed {
                throw TerminalError.message("The interactive shell exited during startup.")
            }
        }
        throw TerminalError.message("The interactive shell did not become ready.")
    }

    func run(_ command: String, timeout: Double) async throws -> TerminalResult {
        try checkWorkspace()
        guard started else {
            throw TerminalError.message("The terminal is not running.")
        }
        if !busy, let pendingMarker, extract(marker: pendingMarker) != nil {
            self.pendingMarker = nil
        }
        guard !busy, pendingMarker == nil else {
            throw TerminalError.message("A terminal command is already running. Send Ctrl-C to interrupt it first.")
        }
        busy = true
        defer { busy = false }

        let marker = "__TALOS_DONE_\(UUID().uuidString)__"
        pendingMarker = marker
        buffer.removeAll()
        // Parse the marker and command together so a command reading from
        // stdin never consumes any of its own completion protocol.
        do {
            try write("__talos_marker='\(marker)'; builtin eval '\(Self.quoted(command))'\n")
        } catch {
            pendingMarker = nil
            throw error
        }

        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let result = extract(marker: marker) {
                pendingMarker = nil
                return result
            }
            if closed {
                return TerminalResult(output: outputText, exitCode: nil, timedOut: false)
            }
            if Date() >= deadline {
                return TerminalResult(output: outputText, exitCode: nil, timedOut: true)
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
    }

    func send(_ text: String) throws {
        try checkWorkspace()
        guard started else {
            throw TerminalError.message("The terminal is not running.")
        }
        try write(text + "\n")
    }

    func read() -> String {
        if let pendingMarker {
            if let result = extract(marker: pendingMarker, consume: !busy) {
                // A concurrent reader may inspect the output but only the
                // active run can consume its completion marker and exit code.
                if !busy { self.pendingMarker = nil }
                return result.output
            }
            // Keep the sentinel while a timed-out command is still active.
            return outputText
        }
        let text = outputText
        buffer.removeAll()
        return text
    }

    func interrupt() throws {
        guard started, !closed else { return }
        try write("\u{03}")
    }

    func close() {
        defer { removeStartupDirectory() }
        guard !closed else { return }
        closed = true
        guard started else { return }
        // A command waiting on stdin must never receive "exit" as user input.
        try? write(pendingMarker == nil ? "exit\n" : "\u{03}")
        if process.isRunning {
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [process] in
                if process.isRunning { process.terminate() }
            }
        }
    }

    // Darwin's canonical PTY input drops bytes on long physical lines.
    // Break the quoted argument at scalar boundaries using line continuations.
    private static func quoted(_ command: String) -> String {
        var result = ""
        result.reserveCapacity(command.utf8.count)
        var bytes = 0
        for scalar in command.unicodeScalars {
            if bytes >= 512 {
                result += "'\\\n'"
                bytes = 0
            }
            if scalar == "'" {
                result += "'\\''"
                bytes += 4
            } else {
                result.unicodeScalars.append(scalar)
                bytes += scalar.utf8.count
            }
        }
        return result
    }

    private var outputText: String {
        Self.clean(String(decoding: buffer, as: UTF8.self))
    }

    private func extract(marker: String, consume: Bool = true) -> TerminalResult? {
        guard let range = buffer.range(of: Data((marker + ":").utf8)),
              let newline = buffer[range.upperBound...].firstIndex(of: 10) else { return nil }
        let code = String(decoding: buffer[range.upperBound..<newline], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let output = Self.clean(String(decoding: buffer[..<range.lowerBound], as: UTF8.self))
        if consume { buffer.removeSubrange(...newline) }
        return TerminalResult(output: output, exitCode: Int(code), timedOut: false)
    }

    private func append(_ data: Data) {
        buffer.append(data)
        if buffer.count > 4_000_000 {
            buffer = Data(buffer.suffix(2_000_000).drop(while: { $0 & 0xc0 == 0x80 }))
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
            if !closed && existing.profile == profile && existing.workspaceIsCurrent { return existing }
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
