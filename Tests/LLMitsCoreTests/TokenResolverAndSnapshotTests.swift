import Foundation
import Security
import Testing
@testable import LLMitsCore

struct TokenResolverAndSnapshotTests {

    // MARK: - Keychain Candidate Ordering

    @Test func currentUserKeychainItemBeatsUnknownRegardlessOfOrder() {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = Date(timeIntervalSince1970: 1_700_010_000)
        let candidates = [
            ClaudeKeychainCandidate(account: "unknown", modificationDate: newer),
            ClaudeKeychainCandidate(account: nil, modificationDate: newer),
            ClaudeKeychainCandidate(account: "other", modificationDate: newer),
            ClaudeKeychainCandidate(account: "bogdan", modificationDate: older),
        ]

        let ordered = TokenResolver.orderedKeychainCandidates(candidates, currentUser: "bogdan")
        #expect(ordered.map(\.account) == ["bogdan", "other", "unknown", nil])
    }

    @Test func newerModificationDateWinsWithinSameTier() {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = Date(timeIntervalSince1970: 1_700_050_000)
        let candidates = [
            ClaudeKeychainCandidate(account: "alice", modificationDate: older),
            ClaudeKeychainCandidate(account: "bob", modificationDate: newer),
        ]

        let ordered = TokenResolver.orderedKeychainCandidates(candidates, currentUser: "charlie")
        #expect(ordered.map(\.account) == ["bob", "alice"])
    }

    // MARK: - TokenResolver Cooldown & Invalidation

    private final class ResolverHarness: @unchecked Sendable {
        var loadCalls = 0
        var nextResult = TokenResolver.LoadResult(credentials: nil, keychainStatus: errSecItemNotFound)
        var probe = TokenResolver.EnvironmentProbe(
            identity: "first@example.com",
            preferredKeychainAccount: "bogdan",
            preferredKeychainModDate: Date(timeIntervalSince1970: 1_700_000_000)
        )
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
    }

    @Test func deniedKeychainErrorPreservesMessageDuringCooldownAndResetsOnInvalidate() async throws {
        let harness = ResolverHarness()
        harness.nextResult = TokenResolver.LoadResult(credentials: nil, keychainStatus: errSecUserCanceled)

        let resolver = TokenResolver(
            loader: {
                harness.loadCalls += 1
                return harness.nextResult
            },
            probeEnvironment: { harness.probe },
            now: { harness.clock }
        )

        // First attempt hits Keychain and fails with user-canceled.
        do {
            _ = try await resolver.resolve(manualToken: "mock-token")
            Issue.record("Expected noCredentials error")
        } catch let ServiceError.noCredentials(msg) {
            #expect(msg == TokenResolver.deniedKeychainMessage)
        }
        #expect(harness.loadCalls == 1)

        // Second attempt inside cooldown skips Keychain AND keeps the denied message
        // (not the generic "Install Claude Code CLI" message).
        harness.clock = harness.clock.addingTimeInterval(30)
        do {
            _ = try await resolver.resolve(manualToken: "mock-token")
            Issue.record("Expected cooldown noCredentials error")
        } catch let ServiceError.noCredentials(msg) {
            #expect(msg == TokenResolver.deniedKeychainMessage)
        }
        #expect(harness.loadCalls == 1)

        // Manual refresh calls invalidateCache(), clearing cooldown immediately.
        harness.nextResult = TokenResolver.LoadResult(
            credentials: .init(accessToken: "fresh-token", expiresAt: harness.clock.timeIntervalSince1970 * 1000 + 3_600_000),
            keychainStatus: errSecSuccess,
            keychainAccount: "bogdan",
            keychainModDate: harness.probe.preferredKeychainModDate
        )
        await resolver.invalidateCache()

        let resolved = try await resolver.resolve(manualToken: "mock-token")
        #expect(resolved == "fresh-token")
        #expect(harness.loadCalls == 2)
    }

    @Test func accountSwitchOrKeychainUpdateInvalidatesCachedTokenAutomatically() async throws {
        let harness = ResolverHarness()
        let validExpiryMs = (harness.clock.timeIntervalSince1970 + 7200) * 1000
        harness.nextResult = TokenResolver.LoadResult(
            credentials: .init(accessToken: "token-A", expiresAt: validExpiryMs),
            keychainStatus: errSecSuccess,
            keychainAccount: "bogdan",
            keychainModDate: harness.probe.preferredKeychainModDate
        )

        let resolver = TokenResolver(
            loader: {
                harness.loadCalls += 1
                return harness.nextResult
            },
            probeEnvironment: { harness.probe },
            now: { harness.clock }
        )

        #expect(try await resolver.resolve(manualToken: "mock-token") == "token-A")
        #expect(harness.loadCalls == 1)

        // Same identity + same Keychain mdat reuses cache without hitting loader.
        #expect(try await resolver.resolve(manualToken: "mock-token") == "token-A")
        #expect(harness.loadCalls == 1)

        // Switching Claude account in ~/.claude.json forces a fresh load even while token-A is unexpired.
        harness.probe = TokenResolver.EnvironmentProbe(
            identity: "second@example.com",
            preferredKeychainAccount: "bogdan",
            preferredKeychainModDate: harness.probe.preferredKeychainModDate
        )
        harness.nextResult = TokenResolver.LoadResult(
            credentials: .init(accessToken: "token-B", expiresAt: validExpiryMs),
            keychainStatus: errSecSuccess,
            keychainAccount: "bogdan",
            keychainModDate: harness.probe.preferredKeychainModDate
        )
        #expect(try await resolver.resolve(manualToken: "mock-token") == "token-B")
        #expect(harness.loadCalls == 2)

        // Rotating the Keychain item (new mdat) also invalidates cache for the same account.
        let rotatedDate = Date(timeIntervalSince1970: 1_700_005_000)
        harness.probe = TokenResolver.EnvironmentProbe(
            identity: "second@example.com",
            preferredKeychainAccount: "bogdan",
            preferredKeychainModDate: rotatedDate
        )
        harness.nextResult = TokenResolver.LoadResult(
            credentials: .init(accessToken: "token-B-rotated", expiresAt: validExpiryMs),
            keychainStatus: errSecSuccess,
            keychainAccount: "bogdan",
            keychainModDate: rotatedDate
        )
        #expect(try await resolver.resolve(manualToken: "mock-token") == "token-B-rotated")
        #expect(harness.loadCalls == 3)
    }

    // MARK: - Snapshot & Cross-Account Isolation

    private func weeklyGroup(_ pct: Double) -> [UsageGroup] {
        [UsageGroup(name: "Weekly Overall", limits: [
            UsageLimit(
                name: "Weekly Overall",
                percentUsed: pct,
                resetAt: Date(timeIntervalSince1970: 1_800_000_000),
                windowType: .weekly
            )
        ])]
    }

    @Test func erroredSnapshotNeverOverwritesIdentityRoster() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("llmits-err-iso-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = UsageSnapshotStore(dbURL: url)
        let accountID = UUID()

        // Clean fetch for account A
        store.save(UsageSnapshot(
            accountID: accountID,
            provider: .anthropic,
            fetchedAt: Date(timeIntervalSince1970: 1_700_000_000),
            identity: "a@example.com",
            groups: weeklyGroup(0.56),
            error: nil
        ))

        // Failed fetch after switching to account B carrying stale groups
        store.save(UsageSnapshot(
            accountID: accountID,
            provider: .anthropic,
            fetchedAt: Date(timeIntervalSince1970: 1_700_001_000),
            identity: "b@example.com",
            groups: weeklyGroup(0.56),
            error: "Keychain access denied"
        ))

        // Account B must NOT be created in identity_snapshots from an error.
        #expect(store.loadIdentity(provider: .anthropic, identity: "b@example.com") == nil)
        // Account A remains clean and case-insensitive lookup works.
        let cachedA = try #require(store.loadIdentity(provider: .anthropic, identity: "A@EXAMPLE.COM"))
        #expect(cachedA.groups.first?.limits.first?.percentUsed == 0.56)
        #expect(cachedA.error == nil)
    }

    @Test func fetchErrorAfterAccountSwitchDoesNotCarryOverPreviousAccountsGroups() {
        let account = Account(provider: .anthropic, displayName: "Claude Code")
        var usage = AccountUsageData(
            id: account.id,
            account: account,
            groups: weeklyGroup(0.56),
            isLoading: true,
            error: nil,
            identity: "old@example.com"
        )

        // Transient error on the SAME identity keeps stale groups.
        usage.applyFetchResult(
            groups: nil,
            error: "Rate limited",
            identity: "old@example.com",
            cachedGroupsForNewIdentity: { nil }
        )
        #expect(usage.groups.first?.limits.first?.percentUsed == 0.56)
        #expect(usage.error == "Rate limited")

        // Switching to a NEW identity without its own cache clears the old groups.
        usage.applyFetchResult(
            groups: nil,
            error: "Keychain denied",
            identity: "new@example.com",
            cachedGroupsForNewIdentity: { nil }
        )
        #expect(usage.groups.isEmpty)
        #expect(usage.identity == "new@example.com")
        #expect(usage.error == "Keychain denied")

        // Switching to a DIFFERENT identity WITH its own cache hydrates its own groups.
        usage.applyFetchResult(
            groups: nil,
            error: "Keychain denied",
            identity: "cached@example.com",
            cachedGroupsForNewIdentity: { self.weeklyGroup(0.12) }
        )
        #expect(usage.groups.first?.limits.first?.percentUsed == 0.12)
        #expect(usage.identity == "cached@example.com")
    }

    @Test func antigravityIdentitySnapshotsPersistAcrossAccountSwitches() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("llmits-agy-roster-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = UsageSnapshotStore(dbURL: url)
        let accountID = UUID()
        let reset = Date(timeIntervalSince1970: 1_800_000_000)

        let groupsA = [UsageGroup(name: "Gemini Models", limits: [
            UsageLimit(name: "Weekly Limit Remaining", percentUsed: 0.06, resetAt: reset, windowType: .weekly),
            UsageLimit(name: "Five Hour Limit Remaining", percentUsed: 0.03, resetAt: reset, windowType: .fiveHour),
        ])]
        let groupsB = [UsageGroup(name: "Gemini Models", limits: [
            UsageLimit(name: "Weekly Limit Remaining", percentUsed: 0.72, resetAt: reset, windowType: .weekly),
            UsageLimit(name: "Five Hour Limit Remaining", percentUsed: 0.45, resetAt: reset, windowType: .fiveHour),
        ])]

        store.save(UsageSnapshot(
            accountID: accountID,
            provider: .antigravity,
            fetchedAt: Date(timeIntervalSince1970: 1_700_000_000),
            identity: "first@gmail.com",
            groups: groupsA,
            error: nil
        ))
        store.save(UsageSnapshot(
            accountID: accountID,
            provider: .antigravity,
            fetchedAt: Date(timeIntervalSince1970: 1_700_001_000),
            identity: "second@gmail.com",
            groups: groupsB,
            error: nil
        ))

        let roster = store.loadIdentities(providers: [.anthropic, .openai, .antigravity])
        #expect(roster.count == 2)
        let first = try #require(roster.first { $0.identity == "first@gmail.com" })
        let second = try #require(roster.first { $0.identity == "second@gmail.com" })
        #expect(first.groups.first?.limits.first?.percentUsed == 0.06)
        #expect(second.groups.first?.limits.first?.percentUsed == 0.72)
    }
}
