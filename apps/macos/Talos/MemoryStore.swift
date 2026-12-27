import Foundation

enum MemoryKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case memory
    case goal

    var id: String { rawValue }
    var title: String { self == .memory ? "Memory" : "Goal" }
    var symbol: String { self == .memory ? "brain" : "target" }
}

enum GoalStatus: String, Codable, CaseIterable, Identifiable, Sendable {
    case active
    case completed

    var id: String { rawValue }
    var title: String { self == .active ? "Active" : "Completed" }
}

struct MemoryItem: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var kind: MemoryKind
    var text: String
    var enabled = true
    var goalStatus: GoalStatus? = nil
    var createdAt = Date()
    var updatedAt = Date()

    var isActiveGoal: Bool {
        kind == .goal && goalStatus == .active
    }
}

@MainActor
final class MemoryStore: ObservableObject {
    @Published private(set) var items: [MemoryItem] = []

    private let fileURL: URL
    @Published private(set) var storageError: String?
    private var readFailed = false

    init(fileURL: URL = MemoryStore.defaultFileURL()) {
        self.fileURL = fileURL
        load()
    }

    nonisolated static func defaultFileURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = support.appendingPathComponent("Talos", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("memories.json")
    }

    var memories: [MemoryItem] {
        items.filter { $0.kind == .memory }
    }

    var goals: [MemoryItem] {
        items.filter { $0.kind == .goal }
    }

    var activeGoals: [MemoryItem] {
        items.filter(\.isActiveGoal)
    }

    var contextSection: String? {
        let memories = items
            .filter { $0.enabled && $0.kind == .memory }
            .map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let goals = items
            .filter { $0.enabled && $0.isActiveGoal }
            .map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !memories.isEmpty || !goals.isEmpty else { return nil }

        var lines = [
            "Persistent memory (managed by the user and Talos; apply when relevant, do not repeat verbatim):",
        ]
        if !memories.isEmpty {
            lines.append("Memories:")
            lines.append(contentsOf: memories.map { "- \($0)" })
        }
        if !goals.isEmpty {
            lines.append("Active goals:")
            lines.append(contentsOf: goals.map { "- \($0)" })
        }
        var section = lines.joined(separator: "\n")
        if section.count > 8_000 {
            section = String(section.prefix(8_000)) + "\n… memory truncated …"
        }
        return section
    }

    @discardableResult
    func add(kind: MemoryKind, text: String, goalStatus: GoalStatus? = nil) -> MemoryItem? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let item = MemoryItem(
            kind: kind,
            text: trimmed,
            goalStatus: kind == .goal ? (goalStatus ?? .active) : nil
        )
        return saveDraft(item) ? item : nil
    }

    func update(_ item: MemoryItem) {
        guard items.contains(where: { $0.id == item.id }) else { return }
        saveDraft(item)
    }

    @discardableResult
    func saveDraft(_ item: MemoryItem) -> Bool {
        var updated = item
        updated.text = updated.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updated.text.isEmpty else { return false }
        updated.updatedAt = Date()
        updated.goalStatus = updated.kind == .memory ? nil : (updated.goalStatus ?? .active)
        var next = items
        if let index = next.firstIndex(where: { $0.id == updated.id }) { next[index] = updated }
        else { next.append(updated) }
        return save(next)
    }

    func setEnabled(_ item: MemoryItem, _ enabled: Bool) {
        guard var current = items.first(where: { $0.id == item.id }) else { return }
        current.enabled = enabled
        saveDraft(current)
    }

    @discardableResult
    func setGoalStatus(_ item: MemoryItem, _ status: GoalStatus) -> Bool {
        guard var current = items.first(where: { $0.id == item.id }), current.kind == .goal else { return false }
        current.goalStatus = status
        return saveDraft(current)
    }

    @discardableResult
    func remove(_ item: MemoryItem) -> Bool {
        guard items.contains(where: { $0.id == item.id }) else { return false }
        return save(items.filter { $0.id != item.id })
    }

    func clearCompletedGoals() {
        _ = save(items.filter { $0.kind != .goal || $0.goalStatus != .completed })
    }

    func reload() { load() }

    private func load() {
        do {
            items = try JSONDecoder().decode([MemoryItem].self, from: Data(contentsOf: fileURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            items = []
        } catch {
            // Only a successful reload can release the write lock on an unreadable store.
            readFailed = true
            storageError = String(localized: "Memories could not be read. The original file was preserved.")
            return
        }
        readFailed = false
        storageError = nil
    }

    private func save(_ next: [MemoryItem]) -> Bool {
        guard !readFailed else { return false }
        do {
            let data = try JSONEncoder().encode(next)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            items = next
            storageError = nil
            return true
        } catch {
            storageError = String(localized: "Could not save memories. Check the folder permissions and available space.")
            return false
        }
    }
}
