@testable import Talos
import Foundation

// Independent reference for short, single-piece inputs. Scan all neighbors
// after every merge, taking the leftmost pair when two ranks tie.
private func referenceCount(_ word: String, ranks: [Data: Int]) -> Int {
    var parts = word.utf8.map { Data([$0]) }
    while parts.count > 1 {
        var best = Int.max
        var left: Int?
        for index in 0..<(parts.count - 1) {
            if let rank = ranks[parts[index] + parts[index + 1]], rank < best {
                best = rank
                left = index
            }
        }
        guard let left else { break }
        let right = parts.remove(at: left + 1)
        parts[left].append(right)
    }
    return parts.count
}

// The harness runs twice in separate processes. This also exercises the real
// cold-start fallback without clearing or mutating the app's static caches.
func checkTokenizer(missingResources: Bool) throws {
    for (provider, model) in [("local", "gpt-4o"), ("anthropic", "gpt-4"), ("openai", "unknown")] {
        guard TokenCounter.family(provider: provider, model: model) == nil,
              !TokenCounter.isExact(provider: provider, model: model),
              TokenCounter.label(provider: provider, model: model) == "Estimate",
              TokenCounter.count("example", provider: provider, model: model) == nil,
              TokenCounter.count(["hello", "world"], provider: provider, model: model) == nil else {
            throw AgentSmoke.Failure("Unsupported model did not fall back to estimates")
        }
    }
    let families: [(TokenizerFamily, String, Int)] = [(.cl100k, "gpt-4", 100_256), (.o200k, "gpt-4o", 199_998)]
    for (family, model, size) in families {
        func count(_ text: String) -> Int? { TokenCounter.count(text, provider: "OpenAI", model: model) }
        func batch(_ texts: [String]) -> Int? { TokenCounter.count(texts, provider: "openCode", model: model) }
        if missingResources {
            guard !TokenCounter.isExact(provider: "openai", model: model),
                  TokenCounter.label(provider: "openai", model: model) == "Estimate",
                  count("hello") == nil, batch(["hello"]) == nil else {
                throw AgentSmoke.Failure("Missing \(family) vocabulary was presented as available")
            }
            continue
        }
        guard TokenCounter.isExact(provider: "openai", model: model),
              TokenCounter.label(provider: "openai", model: model) == family.title,
              TokenCounter.family(provider: "openCode", model: model.uppercased()) == family,
              let vocabulary = TokenizerRegistry.vocabulary(for: family),
              vocabulary.ranks.count == size,
              (0...255).allSatisfy({ vocabulary.ranks[Data([UInt8($0)])] != nil }) else {
            throw AgentSmoke.Failure("Missing or incomplete bundled \(family) vocabulary")
        }
        // cl100k and o200k differ on the same Unicode text. Alternating
        // families here also checks that cached counts stay family-specific.
        let examples = [
            ("", 0, 0), ("hello world", 2, 2), ("antidisestablishmentarianism", 6, 6),
            ("line 1\r\n", 4, 4), ("123456789", 3, 3), ("é", 1, 1), ("e\u{301}", 2, 2),
            ("お誕生日おめでとう", 9, 8), ("안녕하세요", 5, 2), ("🚀", 3, 2),
            ("<|endoftext|><|endofprompt|>", 2, 2), ("你<|endoftext|>好", 3, 3),
            ("<|fim_prefix|>", 1, 6), (" <|foo|>", 4, 5), (" <|foo|><|endoftext|>hello", 6, 7)
        ]
        let expected = examples.map { family == .cl100k ? $0.1 : $0.2 }
        for (index, example) in examples.enumerated() where count(example.0) != expected[index] {
            throw AgentSmoke.Failure("\(family) token count mismatch at fixture \(index)")
        }
        guard batch([]) == 0, batch(examples.map(\.0)) == expected.reduce(0, +),
              batch(["hel", "lo"]) == 2, count("hello") == 1 else {
            throw AgentSmoke.Failure("\(family) merged across a message boundary")
        }
        for unit in ["a", "abab", "abc", "mississippi", "unpredictability", "bookkeeper"] {
            for repeats in [2, 3, 5] {
                let word = String(repeating: unit, count: repeats)
                guard count(word) == referenceCount(word, ranks: vocabulary.ranks) else {
                    throw AgentSmoke.Failure("\(family) heap merges diverged from reference")
                }
            }
        }
        // One long piece stresses stale heap entries. Reuse the same large
        // input as the context meter would during repeated view updates.
        let piece = String(repeating: "a", count: 16_384)
        let start = ContinuousClock.now
        guard count(piece) == 2_048 else { throw AgentSmoke.Failure("\(family) long piece count") }
        let cold = ContinuousClock.now - start
        let cached = ContinuousClock.now
        for _ in 0..<128 where count(piece) != 2_048 { throw AgentSmoke.Failure("\(family) cache mismatch") }
        let warm = ContinuousClock.now - cached
        guard cold < .seconds(10), warm < .seconds(5) else {
            throw AgentSmoke.Failure("\(family) tokenizer stalled, cold \(cold), 128 cached calls \(warm)")
        }
        print("PASS \(family) shipped vocabulary, Unicode, special tokens and merges, cold \(cold), 128 cached calls \(warm)")
    }
    if missingResources { print("PASS missing tokenizer resource and unsupported provider fallback") }
}
