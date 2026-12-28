@testable import Talos
import Foundation

@MainActor
func checkUsageTotals() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("talos-usage-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    var calendar = Calendar(identifier: .gregorian)
    guard let zone = TimeZone(identifier: "Europe/London") else { throw AgentSmoke.Failure("Missing UK timezone") }
    calendar.timeZone = zone
    func date(_ month: Int, _ day: Int, _ hour: Int) throws -> Date {
        guard let result = calendar.date(from: DateComponents(year: 2025, month: month, day: day, hour: hour, minute: 30))
        else { throw AgentSmoke.Failure("Invalid usage fixture date") }
        return result
    }
    let session = UUID()
    var clock = try date(3, 29, 23)
    let invalid = UsageRecord(date: clock, provider: .local, model: "bad", promptTokens: .min,
                              completionTokens: 2, estimated: false, sessionID: session)
    try JSONEncoder().encode([invalid]).write(to: directory.appendingPathComponent("usage.json"))
    let store = UsageStore(directory: directory, calendar: calendar, now: { clock })
    func add(_ prompt: Int, _ completion: Int, estimated: Bool = false) {
        store.record(TokenUsage(prompt: prompt, completion: completion, estimated: estimated, tokenizer: true),
                     provider: .local, model: "fixture", sessionID: session)
    }
    add(3, -1)
    guard store.records.isEmpty, store.dailyTotals(days: .min).isEmpty else {
        throw AgentSmoke.Failure("Invalid usage accepted")
    }
    for (month, day) in [(3, 30), (10, 26)] {
        clock = try date(month, day - 1, 23)
        add(1, 1)
        clock = try date(month, day, 0)
        let start = calendar.startOfDay(for: clock)
        add(2, 3)
        clock = try date(month, day + 1, 12)
        add(3, 4)
        guard store.dailyTotals(days: 2) == [start: 5, calendar.startOfDay(for: clock): 7] else {
            throw AgentSmoke.Failure("Usage window missed a daylight-saving boundary")
        }
    }
    add(.max, 1, estimated: true)
    add(1, .max)
    let saved = UsageStore(directory: directory, calendar: calendar, now: { clock })
    let usage = saved.tokens(for: session)
    guard saved.records.count == 8, saved.records.last?.total == Int.max,
          usage.prompt == .max, usage.completion == .max, usage.total == .max,
          usage.estimated, usage.tokenizer == true, saved.tokens(for: UUID()).total == 0,
          saved.totalTokens == .max, saved.promptTokens == .max, saved.completionTokens == .max,
          saved.dailyTotals(days: .max)[calendar.startOfDay(for: clock)] == Int.max,
          saved.modelTotals.first?.tokens == Int.max else {
        throw AgentSmoke.Failure("Usage overflow or persistence mismatch")
    }
    saved.clear()
    let cleared = UsageStore(directory: directory, calendar: calendar, now: { clock })
    guard cleared.records.isEmpty else { throw AgentSmoke.Failure("Usage clear failed") }
    print("PASS usage overflow, invalid counts, both daylight-saving transitions and persistence")
}
