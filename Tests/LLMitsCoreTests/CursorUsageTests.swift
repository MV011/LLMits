import Foundation
import Testing
@testable import LLMitsCore

struct CursorUsageTests {

    // MARK: - Parser

    private func data(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func limits(
        usage: [String: Any],
        plan: [String: Any]? = nil,
        hardLimit: [String: Any]? = nil
    ) throws -> [UsageLimit] {
        try CursorUsageParser.parse(
            usage: data(usage),
            plan: plan.map { data(["planInfo": $0]) },
            hardLimit: hardLimit.map(data)
        )[0].limits
    }

    /// Shape of a team response (Dec 2026) with made-up amounts; int64 fields are strings.
    private let teamUsage: [String: Any] = [
        "billingCycleEnd": "1800000000000",
        "planUsage": ["includedSpend": 2000, "limit": 2000, "autoPercentUsed": 100, "apiPercentUsed": 100, "totalPercentUsed": 100],
        "spendLimitUsage": [
            "pooledLimit": "1000000", "pooledUsed": 250_050,
            "individualUsed": 12_345, "limitType": "team",
        ],
    ]

    @Test func teamPlanMatchesGrokUsage() throws {
        let groups = try CursorUsageParser.parse(
            usage: data(teamUsage),
            plan: data(["planInfo": ["planName": "Team", "includedUsagePeriod": "INCLUDED_USAGE_PERIOD_MONTHLY"]]),
            hardLimit: data(["hardLimit": 10000])
        )
        #expect(groups.map(\.name) == ["Team plan"])
        let limits = groups[0].limits
        #expect(limits.map(\.name) == ["Monthly limit", "Pay-as-you-go", "Team spend"])

        #expect(limits[0].percentUsed == 1)
        #expect(limits[0].windowType == .monthly)
        #expect(limits[0].resetAt == Date(timeIntervalSince1970: 1_800_000_000))

        // $10,000 is the team's cap, so it must not appear as this user's limit.
        #expect(limits[1].percentDisplay == .none)
        #expect(limits[1].detail == "$123.45 · no personal limit")

        #expect(abs(limits[2].percentUsed - 0.25005) < 0.0001)
        #expect(limits[2].detail == "$2,500.50 / $10,000")
    }

    @Test func weeklyPlanUsesItsOwnReset() throws {
        let row = try limits(
            usage: ["billingCycleEnd": "1800000000000", "planUsage": ["totalPercentUsed": 42.5]],
            plan: ["planName": "Pro", "includedUsagePeriod": "INCLUDED_USAGE_PERIOD_WEEKLY", "includedUsageResetsAt": "1798300000000"]
        )[0]
        #expect(row.name == "Weekly limit")
        #expect(row.windowType == .weekly)
        #expect(row.percentUsed == 0.425)
        #expect(row.resetAt == Date(timeIntervalSince1970: 1_798_300_000))
    }

    @Test func individualHardLimitIsDollarsAndSpendIsCents() throws {
        let row = try #require(try limits(
            usage: ["planUsage": ["totalPercentUsed": 100], "spendLimitUsage": ["individualUsed": 2550, "limitType": "user"]],
            hardLimit: ["hardLimit": 100]
        ).first { $0.name == "Pay-as-you-go" })
        #expect(row.percentUsed == 0.255)
        #expect(row.detail == "$25.50 / $100")
    }

    @Test func teamMemberWithPersonalLimitShowsIt() throws {
        var usage = teamUsage
        usage["spendLimitUsage"] = ["individualUsed": 5000, "individualLimit": 20000, "limitType": "team"]
        let row = try #require(try limits(usage: usage, hardLimit: ["hardLimit": 10000]).first { $0.name == "Pay-as-you-go" })
        #expect(row.percentUsed == 0.25)
        #expect(row.detail == "$50 / $200")
    }

    @Test func disabledPayAsYouGoIsHiddenUnlessSpent() throws {
        let off: [String: Any] = ["noUsageBasedAllowed": true]
        #expect(try limits(usage: ["planUsage": ["totalPercentUsed": 5]], hardLimit: off).map(\.name) == ["Included usage"])

        let spent = try limits(
            usage: ["planUsage": ["totalPercentUsed": 5], "spendLimitUsage": ["individualUsed": 300]],
            hardLimit: off
        )
        #expect(spent.last?.detail == "$3")
    }

    @Test func unlimitedHardLimit() throws {
        let row = try limits(usage: ["planUsage": ["totalPercentUsed": 5]], hardLimit: ["hardLimit": 2_147_483_647]).last
        #expect(row?.detail == "$0 · unlimited")
    }

    @Test func percentFallsBackToSpendAndMissingUsageIsNotZero() throws {
        #expect(try limits(usage: ["planUsage": ["includedSpend": 500, "limit": 2000]])[0].percentUsed == 0.25)

        let missing = try limits(usage: [:])[0]
        #expect(missing.percentDisplay == .none)
        #expect(missing.detail == "No usage data available")
    }

    @Test func nonJSONUsageThrows() {
        #expect(throws: ServiceError.self) {
            try CursorUsageParser.parse(usage: Data("<!doctype html>".utf8), plan: nil, hardLimit: nil)
        }
    }

    // MARK: - Credentials

    private let now = Date(timeIntervalSince1970: 1_798_000_000)

    private func jwt(user: String, expiresIn seconds: TimeInterval) -> String {
        let payload = data(["sub": "auth0|\(user)", "exp": Int(now.timeIntervalSince1970 + seconds)])
        return "eyJh.\(payload.base64EncodedString()).sig"
    }

    @Test func readsOnlyTheSharedSessionFromGrokAuth() throws {
        let shared = jwt(user: "user_A", expiresIn: 3600)
        let legacyEntry = ["key": jwt(user: "xai-user", expiresIn: 7200), "email": "old@example.com"]

        let both = data(["https://auth.x.ai::client": legacyEntry, "cursor::session": ["key": shared]])
        let session = try #require(CursorCredentials.grokSession(fromAuthJSON: both))
        #expect(session.jwt == shared)
        #expect(session.userId == "user_A")

        #expect(CursorCredentials.grokSession(fromAuthJSON: data(["https://auth.x.ai::client": legacyEntry])) == nil)
    }

    @Test func prefersGrokAndSkipsExpiredSessions() {
        let grok = CursorSession(jwt: jwt(user: "user_A", expiresIn: 3600))
        let ide = CursorSession(jwt: jwt(user: "user_B", expiresIn: 3600))
        let expired = CursorSession(jwt: jwt(user: "user_A", expiresIn: -1))

        #expect(CursorCredentials.usable(grok: grok, ide: ide, now: now).map(\.userId) == ["user_A", "user_B"])
        #expect(CursorCredentials.usable(grok: expired, ide: ide, now: now).map(\.userId) == ["user_B"])
        #expect(CursorCredentials.usable(grok: expired, ide: nil, now: now).isEmpty)
    }

    @Test func borrowsTheIDEEmailOnlyForTheSameUser() {
        let grok = CursorSession(jwt: jwt(user: "user_A", expiresIn: 3600))
        let sameUser = CursorSession(jwt: jwt(user: "user_A", expiresIn: -1), email: "a@example.com")
        let otherUser = CursorSession(jwt: jwt(user: "user_B", expiresIn: 3600), email: "b@example.com")

        #expect(CursorCredentials.identity(grok: grok, ide: sameUser, now: now) == "a@example.com")
        #expect(CursorCredentials.identity(grok: grok, ide: otherUser, now: now) == "user_A")
    }

    // MARK: - Migration

    @Test func savedGrokAndCursorAccountsBecomeOne() throws {
        func saved(_ provider: String, _ name: String) -> [String: Any] {
            ["id": UUID().uuidString, "provider": provider, "displayName": name, "tokenKeychainKey": "llmits-\(provider)-x"]
        }
        let json = try JSONSerialization.data(withJSONObject: [
            saved("anthropic", "Claude Code"), saved("cursor", "Cursor Account"),
            saved("grok", "Grok Build"), saved("kimi", "Kimi Code"),
        ])
        let accounts = AccountsViewModel.mergingSharedPlan(try JSONDecoder().decode([Account].self, from: json))
        #expect(accounts.map(\.provider) == [.anthropic, .cursor, .kimi])
        #expect(accounts.map(\.displayName) == ["Claude Code", "Grok / Cursor", "Kimi Code"])
        #expect(accounts[1].tokenKeychainKey == "llmits-cursor-x")
    }

    @Test func unknownProviderStillFailsToDecode() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([Provider].self, from: Data(#"["nope"]"#.utf8))
        }
    }
}
