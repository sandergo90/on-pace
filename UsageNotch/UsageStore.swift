import Foundation
import Observation

@MainActor @Observable
final class UsageStore {
    let preferences: UsagePreferences
    private var states: [QuotaAccount: UsageState] = [:]
    private(set) var compactQuotaResets: [QuotaAccount: Date] = [:]
    private(set) var history: LocalUsageSnapshot?
    private let priceStore = TokenPriceStore()
    private let historyReader = LocalUsageReader()
    private(set) var isRefreshing = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var logsChangedDuringRead = false

    init(preferences: UsagePreferences = UsagePreferences()) {
        self.preferences = preferences
    }

    func state(for account: QuotaAccount) -> UsageState {
        states[account] ?? .loading
    }

    var lastUpdated: Date? {
        states.values.compactMap { $0.reading?.fetchedAt }.max()
    }

    func refresh() {
        refreshHistory()
        Task {
            if await priceStore.refreshIfDue() { logsChanged() }
        }
        guard refreshTask == nil else { return }
        isRefreshing = true
        refreshTask = Task { [weak self] in
            await withTaskGroup(of: (QuotaAccount, Result<UsageReading, UsageFailure>).self) { group in
                var accounts = Provider.allCases.map(\.primaryAccount)
                if let extra = self?.preferences.additionalCodexAccount { accounts.append(extra) }
                for account in accounts {
                    group.addTask {
                        let result = await withCheckedContinuation { continuation in
                            DispatchQueue.global(qos: .utility).async {
                                continuation.resume(returning: QuotaSources.read(account))
                            }
                        }
                        return (account, result)
                    }
                }
                for await (account, result) in group {
                    guard let self else { continue }
                    switch result {
                    case .success(let reading):
                        self.record(reading, for: account)
                    case .failure(let failure):
                        let previous = switch failure {
                        case .signInRequired, .noQuota: nil as UsageReading?
                        case .commandMissing, .timedOut, .unavailable: self.state(for: account).reading
                        }
                        self.states[account] = .unavailable(failure, previous: previous)
                    }
                }
            }
            self?.isRefreshing = false
            self?.refreshTask = nil
        }
    }

    func record(_ reading: UsageReading, for account: QuotaAccount) {
        if let previous = state(for: account).reading, reading.didResetCompactQuota(since: previous) {
            compactQuotaResets[account] = reading.fetchedAt
        }
        states[account] = .current(reading)
    }

    func logsChanged() {
        if historyTask != nil {
            logsChangedDuringRead = true
        } else {
            refreshHistory(delay: .seconds(2))
        }
    }

    private func refreshHistory(delay: Duration = .zero) {
        guard historyTask == nil else { return }
        historyTask = Task { [weak self, historyReader] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let self else { return }
            repeat {
                logsChangedDuringRead = false
                history = await historyReader.read(prices: priceStore.current())
                if logsChangedDuringRead { try? await Task.sleep(for: .seconds(2)) }
            } while logsChangedDuringRead
            historyTask = nil
        }
    }
}
