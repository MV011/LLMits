import AppKit
import Foundation
import SwiftUI

struct AccountUsageData: Identifiable {
    let id: UUID
    let account: Account
    var groups: [UsageGroup]
    var isLoading: Bool
    var error: String?
    /// Identity (email/user id) the live credential belongs to — may differ
    /// from the account's stored display name after a CLI account switch.
    var identity: String?

    /// Reconciles a fetch result into the live dashboard row.
    /// Keeps last-known-good groups on transient errors for the *same* identity,
    /// but refuses to carry over groups from a *different* identity after an
    /// account switch (hydrating the new identity's own cached groups if present).
    mutating func applyFetchResult(
        groups fetchedGroups: [UsageGroup]?,
        error fetchedError: String?,
        identity fetchedIdentity: String?,
        cachedGroupsForNewIdentity: () -> [UsageGroup]?
    ) {
        if let fetchedGroups {
            self.groups = fetchedGroups
        } else {
            let identityChanged: Bool = switch (self.identity, fetchedIdentity) {
            case (nil, _): false
            case let (prev?, next?): prev.localizedCaseInsensitiveCompare(next) != .orderedSame
            case (.some, nil): true
            }
            if identityChanged {
                self.groups = cachedGroupsForNewIdentity() ?? []
            }
        }
        self.isLoading = false
        self.error = fetchedError
        self.identity = fetchedIdentity
    }
}

@MainActor
public class UsageDashboardViewModel: ObservableObject {
    @Published var accountUsages: [AccountUsageData] = []
    @Published var isRefreshing = false
    @Published var lastRefreshed: Date?
    /// Last-known usage per Claude / Codex identity, including accounts that
    /// are not currently logged in.
    @Published var rosterSnapshots: [UsageSnapshot] = []

    public init() {}

    private var refreshTimer: Timer?
    private var resetWatcher: Timer?
    private var credentialWatcher: CredentialWatcher?
    private var wakeObserver: NSObjectProtocol?
    private let snapshotStore = UsageSnapshotStore.shared
    private var errorRetryTask: Task<Void, Never>?
    private var errorRetryCount = 0
    /// Coalesced refresh request that arrived while a refresh was in flight.
    private var pendingRefresh = false
    private var pendingForce = false

    private func service(for provider: Provider) -> UsageService {
        switch provider {
        case .anthropic: return AnthropicService()
        case .openai: return OpenAIService()
        case .antigravity: return AntigravityService()
        case .cursor: return CursorService()
        case .grok: return GrokService()
        case .kimi: return KimiService()
        }
    }

    private var latestAccounts: [Account] = []

    func refreshAll(accounts: [Account], force: Bool = false) {
        latestAccounts = accounts

        // Stale-while-revalidate: keep existing data visible unless this is a forced refresh
        // or we have no cached rows for an account yet. Runs even while a
        // refresh is in flight so added/removed accounts reconcile immediately.
        accountUsages = accounts.map { account in
            if let existing = accountUsages.first(where: { $0.account.id == account.id }) {
                return AccountUsageData(
                    id: account.id,
                    account: account,
                    groups: existing.groups,
                    isLoading: force || existing.groups.isEmpty,
                    error: nil,
                    identity: existing.identity
                )
            }
            return AccountUsageData(
                id: account.id,
                account: account,
                groups: [],
                isLoading: true,
                error: nil,
                identity: nil
            )
        }

        // Guard against concurrent refreshes — coalesce instead of dropping:
        // the in-flight refresh re-runs with the latest accounts when done.
        guard !isRefreshing else {
            pendingRefresh = true
            pendingForce = pendingForce || force
            debugLog("[Dashboard] refresh in progress — queued a follow-up")
            return
        }

        Task {
            isRefreshing = true
            debugLog("[Dashboard] refreshAll with \(accounts.count) accounts (force=\(force))")

            // Explicit manual refresh clears auth caches & Keychain failure
            // cooldowns so retrying after a denied/stale prompt works immediately.
            if force {
                await TokenResolver.shared.invalidateCache()
                TokenCache.shared.invalidateAllProviders()
            }

            // Build service + token map. Sequential: every KeychainManager.load
            // reads the same store, so a per-account task group only added
            // duplicated parsing.
            var tasks: [(UUID, UsageService, String)] = []
            for account in accounts {
                let svc = service(for: account.provider)
                let token = KeychainManager.load(key: account.tokenKeychainKey) ?? "mock"
                tasks.append((account.id, svc, token))
            }

            // Fetch all in parallel
            debugLog("[Dashboard] starting task group with \(tasks.count) tasks")
            await withTaskGroup(of: (UUID, [UsageGroup]?, String?, String?).self) { group in
                for (accountId, svc, token) in tasks {
                    group.addTask { @Sendable in
                        debugLog("[Dashboard] task started for \(accountId)")
                        let identity = await svc.currentIdentity()
                        do {
                            let groups = try await svc.fetchUsage(token: token)
                            debugLog("[Dashboard] task completed for \(accountId) with \(groups.count) groups")
                            return (accountId, groups, nil, identity)
                        } catch {
                            debugLog("[Dashboard] task FAILED for \(accountId): \(error)")
                            return (accountId, nil, error.localizedDescription, identity)
                        }
                    }
                }

                for await (accountId, groups, error, identity) in group {
                    debugLog("[Dashboard] received result for \(accountId)")
                    if let idx = self.accountUsages.firstIndex(where: { $0.id == accountId }) {
                        let provider = self.accountUsages[idx].account.provider
                        self.accountUsages[idx].applyFetchResult(
                            groups: groups,
                            error: error,
                            identity: identity,
                            cachedGroupsForNewIdentity: {
                                guard let identity,
                                      let snap = self.snapshotStore.loadIdentity(provider: provider, identity: identity),
                                      snap.error == nil,
                                      !snap.groups.isEmpty else {
                                    return nil
                                }
                                return snap.groups
                            }
                        )
                        self.persistSnapshot(self.accountUsages[idx])
                    }
                }
            }

            debugLog("[Dashboard] all tasks completed")
            debugLog("[Dashboard] accountUsages count=\(self.accountUsages.count), total groups=\(self.accountUsages.flatMap(\.groups).count)")
            debugLog("[Dashboard] usagesByProvider count=\(self.usagesByProvider.count)")
            for item in self.usagesByProvider {
                debugLog("[Dashboard]   provider=\(item.provider.rawValue) usages=\(item.usages.count) groups=\(item.usages.flatMap(\.groups).count) loading=\(item.usages.map(\.isLoading))")
            }
            lastRefreshed = Date()
            scheduleErrorRetryIfNeeded()

            // A refresh request that arrived while this one was in flight was
            // coalesced into pendingRefresh — run it now with the latest
            // accounts. isRefreshing must be cleared first or the call would
            // just re-arm the flag.
            isRefreshing = false
            if pendingRefresh {
                let force = pendingForce
                pendingRefresh = false
                pendingForce = false
                refreshAll(accounts: latestAccounts, force: force)
            }
        }
    }

    /// After a refresh that left accounts in an error state, retry sooner than the
    /// 10-minute timer — with exponential backoff (60s → 600s cap) so a persistent
    /// failure never hammers anything. Resets once a refresh comes back clean.
    private func scheduleErrorRetryIfNeeded() {
        errorRetryTask?.cancel()
        // Auto-refresh stopped (popover closed) — don't keep polling, a retry
        // could trigger interactive Keychain prompts.
        guard refreshTimer != nil else { return }
        guard accountUsages.contains(where: { $0.error != nil }) else {
            errorRetryCount = 0
            return
        }

        let delay = min(60.0 * pow(2.0, Double(errorRetryCount)), 600.0)
        errorRetryCount += 1
        debugLog("[Dashboard] \(accountUsages.filter { $0.error != nil }.count) account(s) in error, retrying in \(Int(delay))s")

        errorRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            // The popover may have closed while sleeping — re-check before refreshing.
            guard self.refreshTimer != nil else { return }
            self.refreshAll(accounts: self.latestAccounts)
        }
    }

    func refreshOnAppear(accounts: [Account]) {
        latestAccounts = accounts
        hydrateFromSnapshots(accounts: accounts)
        let isStale = lastRefreshed.map { Date().timeIntervalSince($0) > 60 } ?? true
        if isStale {
            refreshAll(accounts: accounts)
        }
        startPeriodicRefresh()
        startResetWatcher()
        startCredentialWatcher()
        startWakeObserver()
    }

    /// Paint last-synced API rows immediately so the popover isn't empty while
    /// the network refresh runs. Countdowns tick from stored `resetAt`.
    private func hydrateFromSnapshots(accounts: [Account]) {
        let snaps = snapshotStore.loadAll()
        accountUsages = accounts.map { account in
            if let existing = accountUsages.first(where: { $0.account.id == account.id }),
               !existing.groups.isEmpty {
                return existing
            }
            if let snap = snaps[account.id] {
                return AccountUsageData(
                    id: account.id,
                    account: account,
                    groups: snap.groups,
                    isLoading: false,
                    error: snap.error,
                    identity: snap.identity
                )
            }
            return AccountUsageData(
                id: account.id,
                account: account,
                groups: [],
                isLoading: true,
                error: nil,
                identity: nil
            )
        }
        if lastRefreshed == nil {
            lastRefreshed = snaps.values.map(\.fetchedAt).max()
        }
        reloadRoster()
    }

    private func persistSnapshot(_ usage: AccountUsageData) {
        guard !usage.groups.isEmpty || usage.error != nil else { return }
        snapshotStore.save(UsageSnapshot(
            accountID: usage.account.id,
            provider: usage.account.provider,
            fetchedAt: Date(),
            identity: usage.identity,
            groups: usage.groups,
            error: usage.error
        ))
        reloadRoster()
    }

    func reloadRoster() {
        rosterSnapshots = snapshotStore.loadIdentities(providers: [.anthropic, .openai])
    }

    func deleteRosterIdentity(_ snapshot: UsageSnapshot) {
        guard let identity = snapshot.identity, !identity.isEmpty else { return }
        snapshotStore.deleteIdentity(provider: snapshot.provider, identity: identity)
        reloadRoster()
    }

    private func startPeriodicRefresh() {
        guard refreshTimer == nil else { return }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshAll(accounts: self.latestAccounts)
            }
        }
    }

    /// When a stored window end is reached, re-fetch so % and the next reset
    /// come from the API instead of staying at the expired snapshot.
    private func startResetWatcher() {
        guard resetWatcher == nil else { return }
        resetWatcher = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.refreshTimer != nil, self.hasExpiredWindow else { return }
                debugLog("[Dashboard] a usage window expired locally — refreshing")
                self.refreshAll(accounts: self.latestAccounts)
            }
        }
    }

    private var hasExpiredWindow: Bool {
        let now = Date()
        return accountUsages
            .flatMap(\.groups)
            .flatMap(\.limits)
            .contains { limit in
                guard let resetAt = limit.resetAt else { return false }
                return resetAt <= now && (lastRefreshed.map { $0 < resetAt } ?? true)
            }
    }

    /// Refresh as soon as a CLI credential changes on disk (login, logout,
    /// account switch, token rotation) instead of waiting for the timer.
    /// While the popover is closed (auto-refresh stopped) nothing is fetched —
    /// the data is just marked stale so reopening refreshes immediately.
    private func startCredentialWatcher() {
        guard credentialWatcher == nil else { return }
        let watcher = CredentialWatcher { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                // A CLI credential changed (login, account switch, token
                // rotation) — drop all cached tokens first, otherwise a
                // still-valid cached token keeps serving the OLD account's
                // data while the identity line already shows the new one.
                await TokenResolver.shared.invalidateCache()
                TokenCache.shared.invalidateAllProviders()
                if self.refreshTimer != nil {
                    self.refreshAll(accounts: self.latestAccounts)
                } else {
                    self.lastRefreshed = nil
                }
            }
        }
        watcher.start()
        credentialWatcher = watcher
    }

    /// Refresh stale data when the Mac wakes from sleep — the 10-minute timer
    /// doesn't fire while asleep, so without this the popover shows old numbers
    /// (and possibly expired-credential errors) right when the user comes back.
    private func startWakeObserver() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.refreshTimer != nil else { return }
                let isStale = self.lastRefreshed.map { Date().timeIntervalSince($0) > 60 } ?? true
                if isStale {
                    debugLog("[Dashboard] system woke, refreshing stale data")
                    self.refreshAll(accounts: self.latestAccounts)
                }
            }
        }
    }

    func stopAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        resetWatcher?.invalidate()
        resetWatcher = nil
        errorRetryTask?.cancel()
        errorRetryTask = nil
        // The credential watcher and wake observer intentionally stay alive —
        // they make no network requests while auto-refresh is stopped, they only
        // invalidate `lastRefreshed` so the next popover open refreshes at once.
    }

    var usagesByProvider: [(provider: Provider, usages: [AccountUsageData])] {
        let grouped = Dictionary(grouping: accountUsages, by: { $0.account.provider })
        return Provider.allCases.compactMap { provider in
            guard let usages = grouped[provider], !usages.isEmpty else { return nil }
            return (provider: provider, usages: usages)
        }
    }
}
