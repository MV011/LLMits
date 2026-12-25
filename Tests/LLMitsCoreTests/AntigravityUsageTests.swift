import Foundation
import SQLite3
import Testing
@testable import LLMitsCore

struct AntigravityUsageTests {
    private let service = AntigravityService()
    private let weeklyReset = "2099-01-08T12:00:00Z"
    private let fiveHourReset = "2099-01-01T17:00:00Z"

    private func parseCLI(_ object: [String: Any]) throws -> [UsageGroup] {
        try service.parseCLIUsageResponse(JSONSerialization.data(withJSONObject: object))
    }

    private func parseSummary(_ object: [String: Any]) throws -> [UsageGroup] {
        try service.parseQuotaSummaryResponse(JSONSerialization.data(withJSONObject: object))
    }

    @Test func parsesAgyCLIUsageJSON() throws {
        let payload: [String: Any] = [
            "conversation_id": "",
            "status": "SUCCESS",
            "response": "Gemini Models\tWeekly Limit Remaining\t97%\t\(weeklyReset)\n",
            "command": [
                "name": "usage",
                "data": [
                    "groups": [
                        [
                            "name": "Gemini Models",
                            "buckets": [
                                [
                                    "id": "gemini-weekly",
                                    "name": "Weekly Limit Remaining",
                                    "description": "You have used some of your weekly limit, it will fully refresh in 6 days, 23 hours.",
                                    "window": "weekly",
                                    "remaining_fraction": 0.9737761616706848,
                                    "reset_time": weeklyReset,
                                ],
                                [
                                    "id": "gemini-5h",
                                    "name": "Five Hour Limit Remaining",
                                    "description": "You have used some of your 5-hour limit, it will fully refresh in 4 hours, 36 minutes.",
                                    "window": "5h",
                                    "remaining_fraction": 0.9232164025306702,
                                    "reset_time": fiveHourReset,
                                ],
                            ],
                        ],
                        [
                            "name": "Claude and GPT models",
                            "buckets": [
                                [
                                    "id": "3p-weekly",
                                    "name": "Weekly Limit Remaining",
                                    "window": "weekly",
                                    "remaining_fraction": 1,
                                    "reset_time": weeklyReset,
                                ],
                                [
                                    "id": "3p-5h",
                                    "name": "Five Hour Limit Remaining",
                                    "window": "5h",
                                    "remaining_fraction": 1,
                                    "reset_time": fiveHourReset,
                                ],
                            ],
                        ],
                        [
                            "name": "Gemini 4 Argon",
                            "buckets": [
                                [
                                    "id": "gemini-argon-wtu-weekly",
                                    "name": "Gemini 4 Argon Weekly Limit",
                                    "window": "weekly",
                                    "remaining_fraction": 1,
                                    "reset_time": weeklyReset,
                                ],
                            ],
                        ],
                    ],
                ],
            ],
        ]

        let groups = try parseCLI(payload)
        #expect(groups.map(\.name) == ["Gemini Models", "Claude and GPT models", "Gemini 4 Argon"])

        let geminiWeekly = try #require(groups[0].limits.first { $0.windowType == .weekly })
        let geminiFiveHour = try #require(groups[0].limits.first { $0.windowType == .fiveHour })
        #expect(geminiWeekly.remainingPercentage(at: Date()) == 97)
        #expect(geminiFiveHour.remainingPercentage(at: Date()) == 92)
        #expect(geminiWeekly.resetAt == TimeFormatter.parseISO8601(weeklyReset))
        #expect(geminiFiveHour.resetAt == TimeFormatter.parseISO8601(fiveHourReset))
        // Baked-in countdown prose is stripped so UsageLimitRow only shows the live countdown.
        #expect(geminiWeekly.detail == nil)
        #expect(geminiFiveHour.detail == nil)

        let argonWeekly = try #require(groups[2].limits.first)
        #expect(argonWeekly.name == "Gemini 4 Argon Weekly Limit")
        #expect(argonWeekly.windowType == .weekly)
        #expect(argonWeekly.percentUsed == 0)
    }

    @Test func preservesNonCountdownDescriptionsAndClampsFractions() throws {
        // Use a reset time ~2h from now so 3h of the 5h window have elapsed
        // (avoiding TimeFormatter's <30m stale-reset heuristic at 100% used).
        let realisticFiveHourReset = Date().addingTimeInterval(2 * 3600).ISO8601Format()
        let payload: [String: Any] = [
            "status": "SUCCESS",
            "command": [
                "name": "usage",
                "data": [
                    "groups": [[
                        "name": "Gemini Models",
                        "buckets": [
                            [
                                "id": "gemini-weekly",
                                "name": "Weekly Limit Remaining",
                                "description": "Pro tier pool",
                                "window": "weekly",
                                "remaining_fraction": 1.2,
                                "reset_time": weeklyReset,
                            ],
                            [
                                "id": "gemini-5h",
                                "name": "Five Hour Limit Remaining",
                                "window": "5h",
                                "remaining_fraction": -0.5,
                                "reset_time": realisticFiveHourReset,
                            ],
                            [
                                "id": "disabled-bucket",
                                "name": "Disabled",
                                "disabled": true,
                                "window": "weekly",
                                "remaining_fraction": 0.5,
                            ],
                        ],
                    ]],
                ],
            ],
        ]

        let groups = try parseCLI(payload)
        #expect(groups.count == 1)
        #expect(groups[0].limits.count == 2)
        #expect(groups[0].limits[0].detail == "Pro tier pool")
        #expect(groups[0].limits[0].percentUsed == 0)
        #expect(groups[0].limits[1].percentUsed == 1)
    }

    @Test func nonSuccessCLIStatusThrowsActionableError() {
        #expect(throws: ServiceError.self) {
            try parseCLI([
                "status": "ERROR",
                "error": "You are not logged into Antigravity. Run agy to sign in.",
            ])
        }
    }

    @Test func legacyCamelCaseQuotaSummaryRemainsSupported() throws {
        let payload: [String: Any] = [
            "response": [
                "groups": [[
                    "displayName": "Gemini Models",
                    "buckets": [[
                        "bucketId": "gemini-weekly",
                        "displayName": "Weekly Limit Remaining",
                        "remaining": ["remainingFraction": 0.65],
                        "resetTime": weeklyReset,
                    ]],
                ]],
            ],
        ]

        let groups = try parseSummary(payload)
        let limit = try #require(groups.first?.limits.first)
        #expect(groups.first?.name == "Gemini Models")
        #expect(limit.windowType == .weekly)
        #expect(abs(limit.percentUsed - 0.35) < 0.0001)
    }

    @Test func findsAgyAcrossStandardInstallLocations() {
        let home = URL(fileURLWithPath: "/Users/example")

        let fromLocalBin = AntigravityService.findAgyExecutable(
            environment: ["PATH": "/usr/bin:/bin"],
            homeDirectory: home,
            isExecutable: { $0 == "/Users/example/.local/bin/agy" }
        )
        #expect(fromLocalBin == "/Users/example/.local/bin/agy")

        let fromPath = AntigravityService.findAgyExecutable(
            environment: ["PATH": "/custom/bin:/usr/bin"],
            homeDirectory: home,
            isExecutable: { $0 == "/custom/bin/agy" || $0 == "/Users/example/.local/bin/agy" }
        )
        #expect(fromPath == "/custom/bin/agy")

        let missing = AntigravityService.findAgyExecutable(
            environment: ["PATH": "/usr/bin:/bin"],
            homeDirectory: home,
            isExecutable: { _ in false }
        )
        #expect(missing == nil)
    }

    // MARK: - Identity Resolution

    private func makeTempHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("llmits-agy-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeJSON(_ object: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: object)
        try data.write(to: url)
    }

    private func makeJWT(payload: [String: Any]) throws -> String {
        let headerData = try JSONSerialization.data(withJSONObject: ["alg": "none"])
        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        func b64url(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return "\(b64url(headerData)).\(b64url(payloadData)).sig"
    }

    @Test func unifiedSessionMarkerPrefersUnifiedOAuthTokenEmail() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let cliDir = home.appendingPathComponent(".gemini/antigravity-cli")
        let unified = cliDir.appendingPathComponent("antigravity-oauth-token-unified")
        let legacy = cliDir.appendingPathComponent("antigravity-oauth-token")
        let marker = home.appendingPathComponent(".gemini/antigravity-unified-session")

        try writeJSON(["id_token_email": "unified@example.com", "unified": true], to: unified)
        try writeJSON(["id_token_email": "legacy@example.com"], to: legacy)
        FileManager.default.createFile(atPath: marker.path, contents: Data())

        // Even if legacy has a newer mtime, the unified marker keeps unified primary.
        let newer = Date().addingTimeInterval(3600)
        try FileManager.default.setAttributes([.modificationDate: newer], ofItemAtPath: legacy.path)

        #expect(AntigravityService.readCurrentIdentitySync(homeDirectory: home, hasAgyCLI: true) == "unified@example.com")
    }

    @Test func withoutUnifiedMarkerPicksMoreRecentlyModifiedTokenFile() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let cliDir = home.appendingPathComponent(".gemini/antigravity-cli")
        let unified = cliDir.appendingPathComponent("antigravity-oauth-token-unified")
        let legacy = cliDir.appendingPathComponent("antigravity-oauth-token")

        try writeJSON(["id_token_email": "unified@example.com"], to: unified)
        try writeJSON(["id_token_email": "legacy@example.com"], to: legacy)

        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = Date(timeIntervalSince1970: 1_700_050_000)
        try FileManager.default.setAttributes([.modificationDate: older], ofItemAtPath: unified.path)
        try FileManager.default.setAttributes([.modificationDate: newer], ofItemAtPath: legacy.path)

        #expect(AntigravityService.readCurrentIdentitySync(homeDirectory: home, hasAgyCLI: true) == "legacy@example.com")
    }

    @Test func fallsBackToJWTIdTokenAndGoogleAccountsJSON() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let cliDir = home.appendingPathComponent(".gemini/antigravity-cli")
        let tokenFile = cliDir.appendingPathComponent("antigravity-oauth-token-unified")
        let jwt = try makeJWT(payload: ["email": "jwt-user@example.com"])
        try writeJSON(["id_token": jwt], to: tokenFile)

        #expect(AntigravityService.readCurrentIdentitySync(homeDirectory: home, hasAgyCLI: true) == "jwt-user@example.com")

        try FileManager.default.removeItem(at: tokenFile)
        let googleAccounts = home.appendingPathComponent(".gemini/google_accounts.json")
        try writeJSON(["active": "legacy-google@example.com"], to: googleAccounts)

        #expect(AntigravityService.readCurrentIdentitySync(homeDirectory: home, hasAgyCLI: true) == "legacy-google@example.com")
    }

    @Test func desktopStateDBFallbackOnlyAppliesWhenAgyCLIIsAbsent() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let stateDB = home.appendingPathComponent(
            "Library/Application Support/Antigravity/User/globalStorage/state.vscdb"
        )
        try FileManager.default.createDirectory(at: stateDB.deletingLastPathComponent(), withIntermediateDirectories: true)

        var db: OpaquePointer?
        try #require(sqlite3_open(stateDB.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value TEXT);", nil, nil, nil) == SQLITE_OK)
        let insertSQL = """
        INSERT INTO ItemTable (key, value)
        VALUES ('antigravityAuthStatus', '{"email":"desktop@example.com","name":"Desktop"}');
        """
        try #require(sqlite3_exec(db, insertSQL, nil, nil, nil) == SQLITE_OK)

        // When agy CLI is installed and logged out, do not report a stale desktop IDE email.
        #expect(AntigravityService.readCurrentIdentitySync(homeDirectory: home, hasAgyCLI: true) == nil)
        // When agy CLI is not installed, fall back to the Antigravity desktop app account.
        #expect(AntigravityService.readCurrentIdentitySync(homeDirectory: home, hasAgyCLI: false) == "desktop@example.com")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LLMITS_ANTIGRAVITY_LIVE_CHECK"] == "1"))
    func liveUsageFromInstalledAgyCLI() async throws {
        let identity = await service.currentIdentity()
        #expect(identity != nil)
        print("Live Antigravity identity: \(identity ?? "nil")")
        let groups = try await service.fetchUsage(token: "mock")
        #expect(!groups.isEmpty)
        let pills = RosterPills.pills(for: .antigravity, groups: groups)
        #expect(!pills.isEmpty)
        for group in groups {
            for limit in group.limits {
                print("Live Antigravity: \(group.name) / \(limit.name) -> \(limit.remainingPercentage(at: Date()))% left")
            }
        }
        for pill in pills {
            print("Live Antigravity roster pill: \(pill.label) -> \(pill.limit?.remainingPercentage(at: Date()) ?? -1)% (\(pill.resetDescription(at: Date())))")
        }
    }
}
