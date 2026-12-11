import Foundation

/// Public standard text-token rates in USD per million tokens.
/// Sources: platform.claude.com/docs/en/about-claude/pricing and developers.openai.com/api/docs/pricing.
enum StandardTokenRates {
    // ECB reference rate, 16 November 2026. One EUR buys this many USD.
    // https://www.ecb.europa.eu/stats/policy_and_exchange_rates/euro_reference_exchange_rates/html/eurofxref-graph-usd.en.html
    private static let usdPerEuro = 1.1014
    static func baseID(_ model: String) -> String {
        model.replacingOccurrences(of: #"-(?:\d{8}|\d{4}-\d{2}-\d{2})$"#, with: "", options: .regularExpression)
    }

    static func euros(_ dollars: Double) -> Double { dollars / usdPerEuro }

    static func price(for id: String) -> ModelRates? {
        func bundled(_ input: Double, _ output: Double, _ cached: Double, longWrite: Double? = nil) -> TokenRate {
            TokenRate(input: input, output: output, cached: cached, write: input * 1.25, longWrite: longWrite ?? input * 2)
        }
        let rate: TokenRate
        let longerContext: Bool
        switch id {
        case "claude-opus-5-5": rate = bundled(4, 20, 0.20)
        case "claude-sonnet-5-5": rate = bundled(2, 10, 0.10)
        case "claude-sonnet-5": rate = bundled(2, 10, 0.20)
        case "claude-haiku-5-5":
            return ModelRates(base: bundled(0.10, 0.50, 0.01), tiers: [100_000: bundled(0.50, 2.50, 0.05)])
        case "claude-fable-5-1", "claude-mythos-5-1": rate = bundled(10, 50, 0.25)
        case "claude-fable-5-2", "claude-mythos-5-2": rate = bundled(8, 40, 0.20)
        case "claude-opus-5", "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6", "claude-opus-4-5":
            rate = bundled(5, 25, 0.50)
        case "claude-sonnet-4-6", "claude-sonnet-4-5", "claude-sonnet-4": rate = bundled(3, 15, 0.30)
        case "claude-haiku-4-5": rate = bundled(1, 5, 0.10)
        case "gpt-6.2-astra": rate = bundled(8, 40, 0.40, longWrite: 20)
        case "gpt-6.2-sol", "gpt-6.1-sol": rate = bundled(2, 10, 0.10, longWrite: 5)
        case "gpt-6.1-terra": rate = bundled(1, 5, 0.05)
        case "gpt-6-astra": rate = bundled(10, 50, 1)
        case "gpt-6-luna": rate = bundled(0.10, 0.50, 0.01)
        case "gpt-6-sol": rate = bundled(2, 10, 0.20)
        case "gpt-5.6", "gpt-5.6-sol": rate = bundled(4, 20, 0.40)
        case "gpt-5.5": rate = bundled(5, 30, 0.50)
        case "gpt-5.4": rate = bundled(2.50, 15, 0.25)
        case "gpt-5.4-mini": rate = bundled(0.75, 4.50, 0.075)
        case "gpt-5.3-codex", "gpt-5.2-codex", "gpt-5.2": rate = bundled(1.75, 14, 0.175)
        default: return nil
        }

        switch id {
        case "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna",
             "gpt-5.6", "gpt-5.6-sol", "gpt-5.5", "gpt-5.4":
            longerContext = true
        default: longerContext = false
        }
        guard longerContext else { return ModelRates(base: rate) }
        let long = TokenRate(input: rate.input * 2, output: rate.output * 1.5, cached: rate.cached.map { $0 * 2 },
                             write: rate.write.map { $0 * 2 }, longWrite: rate.longWrite.map { $0 * 2 })
        return ModelRates(base: rate, tiers: [272_000: long])
    }
}

/// USD per million tokens. A missing cache price matters only when that type of token was used.
struct TokenRate: Codable, Equatable, Sendable {
    let input: Double
    let output: Double
    var cached: Double?
    var write: Double?
    var longWrite: Double?

    func estimate(_ tokens: TokenCounts) -> Double? {
        let shortWrites = tokens.written - tokens.longWrites
        guard tokens.cached == 0 || cached != nil, shortWrites == 0 || write != nil,
              tokens.longWrites == 0 || longWrite != nil else { return nil }
        let uncached = tokens.input - tokens.cached - tokens.written
        let cost = Double(uncached) * input + Double(tokens.output) * output + Double(tokens.cached) * (cached ?? 0)
            + Double(shortWrites) * (write ?? 0) + Double(tokens.longWrites) * (longWrite ?? 0)
        return StandardTokenRates.euros(cost / 1_000_000)
    }

    mutating func keepMissing(from old: Self) {
        cached = cached ?? old.cached
        write = write ?? old.write
        longWrite = longWrite ?? old.longWrite
    }
}

struct ModelRates: Codable, Equatable, Sendable {
    var base: TokenRate
    var tiers: [Int64: TokenRate] = [:]

    func estimate(_ tokens: TokenCounts) -> Double? {
        let threshold = tiers.keys.filter { tokens.input > $0 }.max()
        return (threshold.flatMap { tiers[$0] } ?? base).estimate(tokens)
    }

    mutating func keepMissing(from old: Self) {
        base.keepMissing(from: old.base)
        for (limit, rate) in old.tiers {
            if tiers[limit] == nil { tiers[limit] = rate }
            else { tiers[limit]?.keepMissing(from: rate) }
        }
    }
}
