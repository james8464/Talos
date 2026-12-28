import Foundation
import Darwin

struct BackgroundCommandRecord: Identifiable, Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case running, succeeded, failed, stopped, timedOut, interrupted
    }
    let id: UUID
    let workspace: String
    let command: String
    var status: Status = .running
    var startedAt = Date()
    var endedAt: Date?
    var exitCode: Int32?
    var output = ""
}

/// Callback-owned bytes are lock-protected; process lifecycle and records are
/// exclusively owned by BackgroundCommands. Every pipe is continuously drained.
private final class CommandOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var dropped = 0
    private var eof = false
    func ended() { lock.lock(); eof = true; lock.unlock() }
    var atEnd: Bool { lock.lock(); defer { lock.unlock() }; return eof }
    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(chunk)
        if data.count > 262_144 {
            dropped += data.count - 262_144
            data = Data(data.suffix(262_144))
        }
    }
    var text: String {
        lock.lock(); defer { lock.unlock() }
        return (dropped > 0 ? "[… earlier output truncated …]\n" : "") + String(decoding: data, as: UTF8.self)
    }
}

actor BackgroundCommands {
    static let shared = BackgroundCommands()
    private struct Running {
        let process: Process
        let capture: CommandOutput
        let pipe: Pipe
        let profile: URL?
        var timer: Task<Void, Never>?
    }
    private var records: [UUID: BackgroundCommandRecord] = [:]
    private var running: [UUID: Running] = [:]
    private let storageURL: URL?
    private let limit: Int

    init(storageURL: URL? = BackgroundCommands.defaultURL, limit: Int = 16) {
        self.storageURL = storageURL
        self.limit = max(1, limit)
        if let storageURL, let data = try? Data(contentsOf: storageURL),
           let saved = try? JSONDecoder().decode([BackgroundCommandRecord].self, from: data) {
            // Active jobs were saved alongside the last 100 completed jobs.
            // Recover them before pruning, even if they started much earlier.
            var recovered = false
            let now = Date()
            for var record in saved {
                if record.status == .running {
                    record.status = .interrupted
                    record.endedAt = now
                    recovered = true
                }
                records[record.id] = record
            }
            for record in Self.expired(Array(records.values)) { records[record.id] = nil }
            if recovered { Self.write(records, to: storageURL) }
        }
    }
    private static var defaultURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("Talos/background-commands.json")
    }

    func start(command: String, workspace: String, executable: String = "/bin/zsh", arguments: [String]? = nil,
               profile: URL? = nil, timeout: TimeInterval = 3600) throws -> BackgroundCommandRecord {
        guard running.count < limit else { throw ToolError.message("The background command limit (\(limit)) has been reached. Stop an existing command first.") }
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ToolError.message("A background command is required.") }
        guard command.utf8.count <= 65_536 else { throw ToolError.message("The command exceeds the 64 KB limit.") }
        let root = URL(fileURLWithPath: workspace).standardizedFileURL.path
        let record = BackgroundCommandRecord(id: UUID(), workspace: root, command: command)
        let process = Process(), pipe = Pipe(), capture = CommandOutput()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments ?? ["-lc", command]
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData
            if bytes.isEmpty { capture.ended(); handle.readabilityHandler = nil }
            else { capture.append(bytes) }
        }
        process.terminationHandler = { [weak self] process in
            let code = process.terminationStatus
            Task { await self?.finished(record.id, code: code) }
        }
        do { try process.run() }
        catch { pipe.fileHandleForReading.readabilityHandler = nil; if let profile { try? FileManager.default.removeItem(at: profile) }; throw error }
        try? pipe.fileHandleForWriting.close()
        records[record.id] = record
        running[record.id] = Running(process: process, capture: capture, pipe: pipe, profile: profile)
        running[record.id]?.timer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64((timeout.isFinite ? min(max(timeout, 0.05), 86_400) : 3600) * 1_000_000_000)) }
            catch { return }
            await self?.stop(record.id, workspace: root, timedOut: true)
        }
        prune()
        save()
        return record
    }

    func list(workspace: String) -> [BackgroundCommandRecord] {
        let root = URL(fileURLWithPath: workspace).standardizedFileURL.path
        return records.values.filter { $0.workspace == root }.map { record in
            var value = record
            if let active = running[record.id] { value.output = active.capture.text }
            return value
        }.sorted { $0.startedAt > $1.startedAt }
    }
    func get(_ id: UUID, workspace: String) -> BackgroundCommandRecord? {
        guard var record = records[id],
              record.workspace == URL(fileURLWithPath: workspace).standardizedFileURL.path else { return nil }
        if let active = running[id] { record.output = active.capture.text }
        return record
    }
    @discardableResult
    func stop(_ id: UUID, workspace: String, timedOut: Bool = false) -> Bool {
        guard records[id]?.workspace == URL(fileURLWithPath: workspace).standardizedFileURL.path,
              records[id]?.status == .running, let active = running[id], active.process.isRunning else { return false }
        active.timer?.cancel()
        records[id]?.status = timedOut ? .timedOut : .stopped
        terminate(active.process)
        save()
        return true
    }
    func stopAll() async {
        for (id, active) in running where records[id]?.status == .running && active.process.isRunning {
            active.timer?.cancel()
            records[id]?.status = .stopped
            terminate(active.process)
        }
        // Give termination callbacks time to save output and release pipes.
        let deadline = Date().addingTimeInterval(2)
        while !running.isEmpty && Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        save()
    }
    private func terminate(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        let ownsGroup = getpgid(pid) == pid
        if ownsGroup { kill(-pid, SIGTERM) } else { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            if process.isRunning { kill(ownsGroup ? -pid : pid, SIGKILL) }
        }
    }
    private func finished(_ id: UUID, code: Int32) async {
        guard let active = running[id] else { return }
        active.timer?.cancel()
        // Allow the final readability callback to deliver trailing bytes.
        let deadline = Date().addingTimeInterval(1)
        while !active.capture.atEnd && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        guard running.removeValue(forKey: id) != nil else { return }
        active.pipe.fileHandleForReading.readabilityHandler = nil
        if let profile = active.profile { try? FileManager.default.removeItem(at: profile) }
        records[id]?.output = active.capture.text
        records[id]?.exitCode = code
        records[id]?.endedAt = Date()
        if records[id]?.status == .running { records[id]?.status = code == 0 ? .succeeded : .failed }
        prune()
        save()
    }
    private static func expired(_ completed: [BackgroundCommandRecord]) -> ArraySlice<BackgroundCommandRecord> {
        completed.sorted { ($0.endedAt ?? $0.startedAt) > ($1.endedAt ?? $1.startedAt) }.dropFirst(100)
    }

    private func prune() {
        for record in Self.expired(records.values.filter { running[$0.id] == nil }) {
            records[record.id] = nil
        }
    }

    private func save() {
        if let storageURL { Self.write(records, to: storageURL) }
    }

    private static func write(_ records: [UUID: BackgroundCommandRecord], to storageURL: URL) {
        guard let data = try? JSONEncoder().encode(records.values.sorted { $0.startedAt < $1.startedAt }) else { return }
        try? FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: storageURL, options: .atomic)
    }
}
