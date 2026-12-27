import Foundation

struct SessionPersistence {
    struct Snapshot: Codable {
        let sessions: [Session]
        let selectedID: UUID?
    }

    let fileURL: URL
    private(set) var readError: Error?

    init(fileURL: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.fileURL = fileURL ?? support.appendingPathComponent("Talos/sessions.json")
    }

    mutating func load() throws -> Snapshot? {
        do {
            let data = try Data(contentsOf: fileURL)
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            readError = nil
            return snapshot
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            readError = nil
            return nil
        } catch {
            readError = error
            throw error
        }
    }

    /// Publish the new run only after its prompt, queue and checkpoint are durable together.
    func committing(_ candidate: Session, at index: Int, in sessions: [Session],
                    selectedID: UUID?) throws -> [Session] {
        guard sessions.indices.contains(index), sessions[index].id == candidate.id else {
            throw CocoaError(.fileWriteUnknown)
        }
        var snapshot = sessions
        snapshot[index] = candidate
        try save(sessions: snapshot, selectedID: selectedID)
        return snapshot
    }

    func save(sessions: [Session], selectedID: UUID?) throws {
        if let readError { throw readError }
        let data = try JSONEncoder().encode(Snapshot(sessions: sessions, selectedID: selectedID))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
    }
}
