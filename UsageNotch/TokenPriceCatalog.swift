import Foundation
import OSLog

/// Each timeline contains changes observed on this Mac, in chronological order.
struct TokenPriceCatalog: Codable, Sendable {
    struct Version: Codable, Sendable {
        let since: Date
        let rates: ModelRates
    }

    private(set) var versions: [String: [Version]] = [:]
    private(set) var checkedAt: Date?
    private(set) var revision = 0

    func price(for model: String, at date: Date) -> ModelRates? {
        if let rates = versions[model]?.last(where: { $0.since <= date })?.rates { return rates }
        let base = StandardTokenRates.baseID(model)
        return versions[base]?.last(where: { $0.since <= date })?.rates ?? StandardTokenRates.price(for: base)
    }

    mutating func record(_ prices: [String: ModelRates], at date: Date) {
        // Look up predecessors in the same snapshot for both aliases and dated model IDs.
        let previous = self
        for (model, var rates) in prices {
            let baseID = StandardTokenRates.baseID(model)
            if versions[baseID] == nil, let bundled = StandardTokenRates.price(for: baseID) {
                // Keep the original estimate for old sessions across future app releases, too.
                versions[baseID] = [Version(since: .distantPast, rates: bundled)]
            }
            let old = previous.price(for: model, at: date)
            if let old { rates.keepMissing(from: old) }
            // Store an exact entry even when its initial price equals its alias.
            // A later change to the alias must not silently reprice this version.
            if versions[model]?.last?.rates == rates { continue }
            versions[model, default: []].append(Version(since: old == nil ? .distantPast : date, rates: rates))
            revision += 1
        }
        checkedAt = date
    }
}

enum LiteLLMPrices {
    static func parse(_ data: Data) throws -> [String: ModelRates] {
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        var prices: [String: ModelRates] = [:]
        for (id, value) in rows where !id.contains("/") && !id.contains(":") {
            guard let row = value as? [String: Any], let provider = row["litellm_provider"] as? String,
                  ["openai", "anthropic"].contains(provider),
                  let mode = row["mode"] as? String, ["chat", "responses"].contains(mode),
                  let rates = try? modelRates(row, provider: provider) else { continue }
            prices[id] = rates
        }
        guard !prices.isEmpty else { throw URLError(.cannotParseResponse) }
        return prices
    }

    private static func modelRates(_ row: [String: Any], provider: String) throws -> ModelRates {
        func price(_ key: String) throws -> Double? {
            guard let raw = row[key] else { return nil }
            guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue >= 0, (value.doubleValue * 1_000_000).isFinite else {
                throw URLError(.cannotParseResponse)
            }
            return value.doubleValue * 1_000_000
        }
        func rate(_ suffix: String) throws -> TokenRate {
            guard let input = try price("input_cost_per_token" + suffix),
                  let output = try price("output_cost_per_token" + suffix), input > 0, output > 0 else {
                throw URLError(.cannotParseResponse)
            }
            let retention = provider == "anthropic" ? "_above_1hr" : "_above_12hr"
            return try TokenRate(input: input, output: output, cached: price("cache_read_input_token_cost" + suffix),
                                 write: price("cache_creation_input_token_cost" + suffix),
                                 longWrite: price("cache_creation_input_token_cost" + retention + suffix))
        }
        var rates = try ModelRates(base: rate(""))
        // Only standard text pricing. Ignore the separate batch, fast and other service tiers.
        for key in row.keys where key.hasPrefix("input_cost_per_token_above_") && key.hasSuffix("_tokens") {
            let amount = key.dropFirst("input_cost_per_token_above_".count).dropLast("_tokens".count)
            let thousands = amount.hasSuffix("k")
            guard let n = Int64(thousands ? amount.dropLast() : amount), n > 0, n <= Int64.max / 1000 else {
                throw URLError(.cannotParseResponse)
            }
            rates.tiers[n * (thousands ? 1000 : 1)] = try rate(String(key.dropFirst("input_cost_per_token".count)))
        }
        return rates
    }
}

actor TokenPriceStore {
    private static let source = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!
    private let file: URL
    private var catalog: TokenPriceCatalog?
    private var retryAfter = Date.distantPast
    private var refreshing = false

    init(file: URL = URL.applicationSupportDirectory.appending(path: "be.kodeus.UsageNotch/token-prices-v1.json")) {
        self.file = file
    }

    func current() -> TokenPriceCatalog {
        if let catalog { return catalog }
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(TokenPriceCatalog.self, from: $0) }
        let loaded = saved ?? TokenPriceCatalog()
        catalog = loaded
        return loaded
    }

    func refreshIfDue(now: Date = .now, download: @Sendable () async throws -> Data = fetch) async -> Bool {
        var next = current()
        guard !refreshing, now >= retryAfter, next.checkedAt.map({ now.timeIntervalSince($0) >= 86_400 }) ?? true
        else { return false }
        refreshing = true
        defer { refreshing = false }
        do {
            let prices = try LiteLLMPrices.parse(await download())
            let previousRevision = next.revision
            next.record(prices, at: now)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
            catalog = next
            return next.revision != previousRevision
        } catch {
            retryAfter = now.addingTimeInterval(3600)
            Logger(subsystem: "be.kodeus.UsageNotch", category: "Pricing").warning("Price refresh failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    static func fetch() async throws -> Data {
        let request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}
