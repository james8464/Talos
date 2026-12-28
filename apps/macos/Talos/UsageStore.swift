import Foundation

struct UsageRecord: Codable, Identifiable, Equatable {
    var id = UUID()
    var date = Date()
    var provider: Provider
    var model: String
    var promptTokens: Int
    var completionTokens: Int
    var estimated: Bool
    var tokenizer: Bool? = nil
    var sessionID: UUID?

    var total: Int { TokenUsage.addingCounts(promptTokens, completionTokens) }
}

@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var records: [UsageRecord] = []

    private let directory: URL
    private let calendar: Calendar
    private let now: () -> Date

    private static var defaultDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("Talos", isDirectory: true)
    }

    private var fileURL: URL {
        directory.appendingPathComponent("usage.json")
    }

    init(directory: URL? = nil, calendar: Calendar = .autoupdatingCurrent, now: @escaping () -> Date = { Date() }) {
        self.directory = directory ?? Self.defaultDirectory
        self.calendar = calendar
        self.now = now
        load()
        prune()
    }

    func record(_ usage: TokenUsage, provider: Provider, model: String, sessionID: UUID?) {
        guard usage.prompt >= 0, usage.completion >= 0 else { return }
        records.append(UsageRecord(
            date: now(),
            provider: provider,
            model: model,
            promptTokens: usage.prompt,
            completionTokens: usage.completion,
            estimated: usage.estimated,
            tokenizer: usage.tokenizer,
            sessionID: sessionID
        ))
        prune()
        save()
    }

    func tokens(for sessionID: UUID) -> TokenUsage {
        records.lazy
            .filter { $0.sessionID == sessionID }
            .reduce(TokenUsage(prompt: 0, completion: 0, estimated: false)) { total, record in
                TokenUsage(
                    prompt: TokenUsage.addingCounts(total.prompt, record.promptTokens),
                    completion: TokenUsage.addingCounts(total.completion, record.completionTokens),
                    estimated: total.estimated || record.estimated,
                    tokenizer: (total.tokenizer == true || record.tokenizer == true) ? true : nil
                )
            }
    }

    func dailyTotals(days: Int) -> [Date: Int] {
        guard days > 0 else { return [:] }
        let today = calendar.startOfDay(for: now())
        // Retention spans at most 366 calendar dates including today.
        guard let start = calendar.date(byAdding: .day, value: 1 - min(days, 366), to: today),
              let end = calendar.date(byAdding: .day, value: 1, to: today) else { return [:] }
        var totals: [Date: Int] = [:]
        for record in records where record.date >= start && record.date < end {
            let day = calendar.startOfDay(for: record.date)
            totals[day] = TokenUsage.addingCounts(totals[day, default: 0], record.total)
        }
        return totals
    }

    var totalTokens: Int {
        records.reduce(0) { TokenUsage.addingCounts($0, $1.total) }
    }

    var promptTokens: Int {
        records.reduce(0) { TokenUsage.addingCounts($0, $1.promptTokens) }
    }

    var completionTokens: Int {
        records.reduce(0) { TokenUsage.addingCounts($0, $1.completionTokens) }
    }

    var hasEstimates: Bool {
        records.contains { $0.estimated }
    }

    var modelTotals: [(model: String, tokens: Int)] {
        var totals: [String: Int] = [:]
        for record in records {
            let key = "\(record.provider.title) · \(record.model)"
            totals[key] = TokenUsage.addingCounts(totals[key, default: 0], record.total)
        }
        return totals.map { (model: $0.key, tokens: $0.value) }
            .sorted { $0.tokens > $1.tokens }
    }

    func clear() {
        records = []
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([UsageRecord].self, from: data) else {
            return
        }
        records = decoded.filter { $0.promptTokens >= 0 && $0.completionTokens >= 0 }
    }

    private func prune() {
        guard let cutoff = calendar.date(byAdding: .day, value: -365, to: now()) else { return }
        records.removeAll { $0.date < cutoff }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Usage history is best-effort; live counters still work for this session.
        }
    }
}
