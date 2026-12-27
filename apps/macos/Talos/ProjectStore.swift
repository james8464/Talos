import Foundation

struct Project: Identifiable, Codable, Equatable {
    var id = UUID()
    var path: String
    var name: String
    var lastOpened = Date()
}

@MainActor
final class ProjectStore: ObservableObject {
    @Published private(set) var projects: [Project] = []

    private let storageURL: URL?

    private var directory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("Talos", isDirectory: true)
    }

    private var fileURL: URL {
        storageURL ?? directory.appendingPathComponent("projects.json")
    }

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        load()
    }

    var sorted: [Project] {
        projects.sorted { $0.lastOpened > $1.lastOpened }
    }

    @discardableResult
    func open(path: String) -> Project {
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        if let index = projects.firstIndex(where: { $0.path == url.path }) {
            projects[index].lastOpened = Date()
            let project = projects[index]
            save()
            return project
        }
        let project = Project(
            path: url.path,
            name: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        )
        projects.append(project)
        save()
        return project
    }

    func rename(_ project: Project, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        projects[index].name = String(trimmed.prefix(80))
        save()
    }

    func remove(_ project: Project) {
        projects.removeAll { $0.id == project.id }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([Project].self, from: data) else {
            return
        }
        projects = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(projects) else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Project history is best-effort; the workspace path remains the source of truth.
        }
    }
}

