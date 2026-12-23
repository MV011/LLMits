import Foundation

/// Fetches usage for the shared Grok / Cursor plan.
///
/// Calls the same `aiserver.v1.DashboardService` methods as `grok usage`. The
/// older cursor.com cookie endpoints report a team member's individual tier
/// ("Free") instead of the team plan, so they are not used.
struct CursorService: UsageService {
    private static let providerKey = "cursor"
    private static let baseURL = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService")!
    private static let signInMessage = "Not signed in. Run `grok login` or sign in to Cursor, then retry."

    /// The account is always the one signed in locally, so `token` is unused.
    func fetchUsage(token: String) async throws -> [UsageGroup] {
        if RateLimiter.shared.isLimited(Self.providerKey) {
            debugLog("[Cursor] rate limited for \(RateLimiter.shared.remainingSeconds(Self.providerKey))s more")
            throw ServiceError.httpError(429)
        }

        for session in await CursorCredentials.sessions() {
            do {
                return try await fetch(session)
            } catch ServiceError.httpError(let code) where code == 401 || code == 403 {
                debugLog("[Cursor] session rejected with \(code), trying the next one")
            }
        }
        throw ServiceError.noCredentials(Self.signInMessage)
    }

    func currentIdentity() async -> String? {
        await CursorCredentials.currentIdentity()
    }

    private func fetch(_ session: CursorSession) async throws -> [UsageGroup] {
        async let usage = call("GetCurrentPeriodUsage", session)
        async let plan = optionalCall("GetPlanInfo", session)
        async let hardLimit = optionalCall("GetHardLimit", session)

        let bodies = try await (usage: usage, plan: plan, hardLimit: hardLimit)
        // An optional call may have just recorded a 429; keep that backoff.
        if !RateLimiter.shared.isLimited(Self.providerKey) {
            RateLimiter.shared.clear(Self.providerKey)
        }
        return try CursorUsageParser.parse(usage: bodies.usage, plan: bodies.plan, hardLimit: bodies.hardLimit)
    }

    /// Plan name and cap only add detail, so losing them must not hide usage.
    private func optionalCall(_ method: String, _ session: CursorSession) async -> Data? {
        do {
            return try await call(method, session)
        } catch {
            debugLog("[Cursor] \(method) failed (continuing): \(error)")
            return nil
        }
    }

    private func call(_ method: String, _ session: CursorSession) async throws -> Data {
        var request = URLRequest(url: Self.baseURL.appendingPathComponent(method))
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("Bearer \(session.jwt)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.timeoutInterval = 10

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ServiceError.invalidResponse
        }
        if http.statusCode == 429 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            RateLimiter.shared.recordLimit(Self.providerKey, retryAfter: retryAfter)
        }
        guard http.statusCode == 200 else {
            throw ServiceError.httpError(http.statusCode)
        }
        return data
    }
}
