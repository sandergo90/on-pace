import Foundation
import Observation

@MainActor @Observable
final class UsageStore {
    let preferences: UsagePreferences
    private var states: [QuotaAccount: UsageState] = [:]
    private(set) var compactQuotaResets: [QuotaAccount: Date] = [:]
    private(set) var history: LocalUsageSnapshot?
    @ObservationIgnored private lazy var watcher = UsageLogWatcher { [weak self] in self?.logsChanged() }
    @ObservationIgnored private var codexHomes: [URL] = []
    @ObservationIgnored private var refreshPending = false
    private let priceStore = TokenPriceStore()
    private let historyReader = LocalUsageReader()
    private(set) var isRefreshing = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var logsChangedDuringRead = false

    init(preferences: UsagePreferences = UsagePreferences()) {
        self.preferences = preferences
    }

    func stopWatching() { watcher.stop() }

    func account(for provider: Provider) -> QuotaAccount {
        provider == .claude ? .claude : .codex(preferences.accounts.visible.first?.home ?? preferences.accounts.primary)
    }

    func state(for account: QuotaAccount) -> UsageState {
        states[account] ?? .loading
    }

    var lastUpdated: Date? {
        states.values.compactMap { $0.reading?.fetchedAt }.max()
    }

    func refresh() {
        preferences.accounts.scan()
        let homes = preferences.accounts.visible.map(\.home)
        let accounts = [QuotaAccount.claude] + homes.map(QuotaAccount.codex)
        if codexHomes != homes {
            codexHomes = homes
            states = states.filter { accounts.contains($0.key) }
            compactQuotaResets = compactQuotaResets.filter { accounts.contains($0.key) }
            history = nil
            if historyTask != nil { logsChangedDuringRead = true }
            if refreshTask != nil { refreshPending = true }
        }
        watcher.updateRoots(codexHomes: homes)
        refreshHistory()
        Task {
            if await priceStore.refreshIfDue() { logsChanged() }
        }
        guard refreshTask == nil else { return }
        isRefreshing = true
        refreshTask = Task { [weak self] in
            await withTaskGroup(of: (QuotaAccount, Result<UsageReading, UsageFailure>).self) { group in
                var queue = accounts.makeIterator()
                func enqueue(_ account: QuotaAccount) {
                    group.addTask {
                        let result = await withCheckedContinuation { continuation in
                            DispatchQueue.global(qos: .utility).async {
                                continuation.resume(returning: QuotaSources.read(account))
                            }
                        }
                        return (account, result)
                    }
                }
                // Keep the number of simultaneous CLI processes bounded as profiles are added.
                for _ in 0..<3 {
                    if let account = queue.next() { enqueue(account) }
                }
                while let (account, result) = await group.next() {
                    guard let self else { break }
                    if !self.refreshPending, let next = queue.next() { enqueue(next) }
                    if case .codex(let home) = account, !self.codexHomes.contains(home) { continue }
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
            guard let self else { return }
            isRefreshing = false
            refreshTask = nil
            if refreshPending {
                refreshPending = false
                refresh()
            }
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
                let homes = codexHomes
                let snapshot = await historyReader.read(prices: priceStore.current(), codexHomes: homes)
                if homes == codexHomes { history = snapshot }
                if logsChangedDuringRead { try? await Task.sleep(for: .seconds(2)) }
            } while logsChangedDuringRead
            historyTask = nil
        }
    }
}
