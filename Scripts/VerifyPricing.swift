// Run from the repository root:
// swiftc -swift-version 6 -parse-as-library UsageNotch/{LocalUsage,Quota,UsageFormat,StandardTokenRates,TokenPriceCatalog}.swift Scripts/VerifyPricing.swift -o /tmp/onpace-verify-pricing && /tmp/onpace-verify-pricing
import Foundation

@main
struct VerifyPricing {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessions = directory.appending(path: "sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        setenv("CODEX_HOME", directory.path, 1)
        setenv("CLAUDE_CONFIG_DIR", directory.path, 1)
        let file = directory.appending(path: "prices.json")
        let start = Date.now.addingTimeInterval(-2 * 86_400)
        let nextDay = start.addingTimeInterval(86_400)
        let store = TokenPriceStore(file: file)
        let reader = LocalUsageReader()

        // Two requests in the same file, on opposite sides of the observed price change.
        let lines = [
            #"{"type":"turn_context","payload":{"model":"gpt-example-2026-10-01"}}"#,
            event(at: start.addingTimeInterval(-10), total: 10_000),
            event(at: nextDay.addingTimeInterval(10), total: 20_000)
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: sessions.appending(path: "meter.jsonl"),
                                                         atomically: true, encoding: .utf8)
        func value(_ store: TokenPriceStore) async -> Double? {
            let history = await reader.read(prices: store.current(), codexHomes: [directory])
            let days = history.values[.codex]!.daily.filter { $0.tokens > 0 }
            precondition(days.reduce(0) { $0 + $1.tokens } == 20_000)
            guard !days.contains(where: \.hasUnpricedUsage) else { return nil }
            return days.reduce(0) { $0 + ($1.knownValue ?? 0) }
        }
        let before = await value(store)
        precondition(before == nil)
        let initial = Data("""
        {
          "gpt-example": {
            "litellm_provider": "openai",
            "mode": "responses",
            "input_cost_per_token": 2e-06,
            "output_cost_per_token": 1e-05
          },
          "claude-example": {
            "litellm_provider": "anthropic",
            "mode": "chat",
            "input_cost_per_token": 4e-06,
            "output_cost_per_token": 2e-05,
            "cache_read_input_token_cost": 2e-07,
            "cache_creation_input_token_cost": 5e-06,
            "cache_creation_input_token_cost_above_1hr": 8e-06,
            "input_cost_per_token_above_100k_tokens": 8e-06,
            "output_cost_per_token_above_100k_tokens": 3e-05,
            "cache_read_input_token_cost_above_100k_tokens": 4e-07,
            "cache_creation_input_token_cost_above_100k_tokens": 1e-05,
            "cache_creation_input_token_cost_above_1hr_above_100k_tokens": 1.6e-05
          }
        }
        """.utf8)
        let first = await store.refreshIfDue(now: start) { initial }
        precondition(first)
        let backfilled = await value(store)
        close(backfilled, usd: 0.04)

        let reopened = TokenPriceStore(file: file)
        let offline = await value(reopened)
        close(offline, usd: 0.04)
        _ = await reopened.refreshIfDue(now: nextDay.addingTimeInterval(-1)) { fatalError("Fetched twice within 24h") }
        let changed = Data("""
        {
          "gpt-example": {
            "litellm_provider": "openai",
            "mode": "responses",
            "input_cost_per_token": 4e-06,
            "output_cost_per_token": 1e-05
          }
        }
        """.utf8)
        let second = await reopened.refreshIfDue(now: nextDay) { changed }
        precondition(second)
        let repriced = await value(reopened)
        close(repriced, usd: 0.06)

        // The abbreviated second download must retain Claude, including the long-context cache rates.
        let cached = await reopened.current()
        let tokens = TokenCounts(input: 150_000, output: 1000, cached: 80_000, written: 50_000, longWrites: 20_000)
        close(cached.price(for: "claude-example", at: nextDay)?.estimate(tokens), usd: 0.842)
        _ = await reopened.refreshIfDue(now: nextDay.addingTimeInterval(86_400)) { Data("{}".utf8) }
        let saved = await TokenPriceStore(file: file).current()
        precondition(saved.checkedAt == nextDay)
        close(saved.price(for: "claude-example", at: nextDay)?.estimate(tokens), usd: 0.842)
        let shared = directory.appending(path: "shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: shared.appending(path: "sessions"), withDestinationURL: sessions)
        let other = directory.appending(path: "other")
        let logs = other.appending(path: "sessions")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try (event(at: nextDay, total: 45) + "\n").write(
            to: logs.appending(path: "another.jsonl"), atomically: true, encoding: .utf8
        )
        let combined = await reader.read(prices: cached, codexHomes: [directory, shared, other])
        precondition(combined.values[.codex]?.daily.reduce(0) { $0 + $1.tokens } == 20_045)
        let hidden = await reader.read(prices: cached, codexHomes: [other])
        precondition(hidden.values[.codex]?.daily.reduce(0) { $0 + $1.tokens } == 45)
        let linkedOnly = await reader.read(prices: cached, codexHomes: [shared])
        precondition(linkedOnly.values[.codex]?.daily.reduce(0) { $0 + $1.tokens } == 20_000)
        print("Verified shared and independent session folders and hidden accounts.")
        print("Verified billing history, offline relaunch, daily refresh, partial feeds and cache tiers.")
    }

    private static func event(at date: Date, total: Int) -> String {
        #"{"timestamp":"\#(date.ISO8601Format())","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(total),"output_tokens":0}}}}"#
    }

    private static func close(_ value: Double?, usd: Double) {
        precondition(value.map { abs($0 - StandardTokenRates.euros(usd)) < 1e-10 } == true, "Wrong estimate for USD \(usd)")
    }
}
