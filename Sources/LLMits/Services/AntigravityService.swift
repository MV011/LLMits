import Foundation
import SQLite3

/// Pre-resolved Antigravity server info (discovered BEFORE entering async task groups).
struct AntigravityServerInfo: Sendable {
    let pid: String
    let csrfToken: String
    let extensionPort: Int?
    let listeningPorts: [Int]
}

/// Discovers Antigravity desktop app and `agy` CLI language servers. MUST be called
/// outside of Swift concurrency task groups — Process.waitUntilExit() deadlocks
/// inside the cooperative thread pool executor.
func discoverAntigravityServers() -> [AntigravityServerInfo] {
    guard let output = ProcessRunner.captureOutput(
        executable: "/bin/ps",
        arguments: ["-ax", "-o", "pid=,command="]
    ) else {
        debugLog("[Antigravity] ps failed")
        return []
    }
    var servers: [AntigravityServerInfo] = []

    for line in output.components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { continue }

        let parts = trimmed.split(separator: " ", maxSplits: 1)
        guard let pid = parts.first else { continue }
        let command = parts.count > 1 ? String(parts[1]) : trimmed

        guard isAntigravityLanguageServer(command) || isAgyServerProcess(command) else {
            continue
        }

        var csrfToken = ""
        if let r = command.range(of: "--csrf_token ") {
            csrfToken = String(command[r.upperBound...].split(separator: " ").first ?? "")
        }

        var extPort: Int? = nil
        if let r = command.range(of: "--extension_server_port ") {
            extPort = Int(command[r.upperBound...].split(separator: " ").first ?? "")
        }

        let listeningPorts = discoverListeningPorts(pid: String(pid))
        debugLog("[Antigravity] discovered pid=\(pid) csrf=\(csrfToken.isEmpty ? "none" : "set") ports=\(listeningPorts) extPort=\(extPort.map(String.init) ?? "nil")")

        servers.append(AntigravityServerInfo(
            pid: String(pid),
            csrfToken: csrfToken,
            extensionPort: extPort,
            listeningPorts: listeningPorts
        ))
    }

    return servers
}

private func isAntigravityLanguageServer(_ command: String) -> Bool {
    let lower = command.lowercased()
    guard lower.contains("language_server") else { return false }
    return lower.contains("antigravity")
        || lower.contains("antigravity-ide")
        || lower.contains("/antigravity/")
}

private func isAgyServerProcess(_ command: String) -> Bool {
    // Match only an `agy` executable (first token's basename) — substring
    // matching would false-positive on paths like ~/projects/agy-tools.
    let firstToken = command.split(separator: " ", maxSplits: 1).first.map(String.init) ?? command
    return URL(fileURLWithPath: firstToken).lastPathComponent == "agy"
}

private func discoverListeningPorts(pid: String) -> [Int] {
    guard let output = ProcessRunner.captureOutput(
        executable: "/usr/sbin/lsof",
        arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", pid]
    ) else { return [] }

    var ports: [Int] = []

    for line in output.components(separatedBy: "\n") {
        // Example: agy 12345 user 8u IPv4 ... TCP 127.0.0.1:54321 (LISTEN)
        guard let range = line.range(of: "127.0.0.1:") else { continue }
        let after = line[range.upperBound...]
        let portStr = after.prefix(while: { $0.isNumber })
        if let port = Int(portStr) {
            ports.append(port)
        }
    }

    return Array(Set(ports)).sorted()
}

/// Fetches Antigravity usage via three strategies:
///
/// 1. **Primary: `agy` CLI** — `agy -p /usage --output-format json`, which handles
///    OS keyring auth, token refresh, and quota loading without starting a turn or
///    requiring a running local server.
///
/// 2. **Fallback: Language Server** — `RetrieveUserQuotaSummary` / `GetUserStatus`
///    on a running Antigravity desktop app or `agy` local server.
///
/// 3. **Fallback: Cloud API** — `retrieveUserQuotaSummary` / `fetchAvailableModels`
///    with legacy `~/.gemini/oauth_creds.json` OAuth credentials.
struct AntigravityService: UsageService {
    private static let providerKey = "antigravity"
    private static let codeAssistEndpoint = "https://cloudcode-pa.googleapis.com/v1internal"

    /// Locates the `agy` binary across `PATH` and standard macOS install locations
    /// (GUI apps launched from Finder/launchd have a minimal `PATH` without `~/.local/bin`).
    static func findAgyExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        var candidates: [String] = []
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("agy").path)
            }
        }
        candidates.append(contentsOf: [
            homeDirectory.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            homeDirectory.appendingPathComponent(".gemini/antigravity-cli/bin/agy").path,
        ])

        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate).inserted {
            if isExecutable(candidate) {
                return candidate
            }
        }
        return nil
    }

    /// The active Google account email for Antigravity.
    ///
    /// Precedence matches `fetchUsage`:
    /// 1. `agy` CLI OAuth token files in `~/.gemini/antigravity-cli/`
    ///    (`antigravity-oauth-token-unified` / `antigravity-oauth-token`)
    /// 2. Legacy `~/.gemini/google_accounts.json`
    /// 3. Antigravity desktop app `state.vscdb` (`antigravityAuthStatus`) when
    ///    the `agy` CLI is not installed (avoiding a stale IDE email after `agy logout`).
    func currentIdentity() async -> String? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: Self.readCurrentIdentitySync())
            }
        }
    }

    static func readCurrentIdentitySync(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        hasAgyCLI: Bool? = nil
    ) -> String? {
        let fm = FileManager.default
        let cliDir = homeDirectory.appendingPathComponent(".gemini/antigravity-cli")
        let unifiedFile = cliDir.appendingPathComponent("antigravity-oauth-token-unified")
        let legacyFile = cliDir.appendingPathComponent("antigravity-oauth-token")
        let unifiedMarker = homeDirectory.appendingPathComponent(".gemini/antigravity-unified-session")

        let tokenFiles: [URL]
        if fm.fileExists(atPath: unifiedMarker.path) {
            tokenFiles = [unifiedFile, legacyFile]
        } else {
            let unifiedDate = (try? fm.attributesOfItem(atPath: unifiedFile.path)[.modificationDate] as? Date) ?? .distantPast
            let legacyDate = (try? fm.attributesOfItem(atPath: legacyFile.path)[.modificationDate] as? Date) ?? .distantPast
            tokenFiles = legacyDate > unifiedDate ? [legacyFile, unifiedFile] : [unifiedFile, legacyFile]
        }

        for file in tokenFiles {
            if let email = readEmailFromOAuthTokenFile(file) {
                return email
            }
        }

        let legacyGoogleAccounts = homeDirectory.appendingPathComponent(".gemini/google_accounts.json")
        if let data = try? Data(contentsOf: legacyGoogleAccounts),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let active = normalizedEmail(json["active"] as? String) {
            return active
        }

        let agyInstalled = hasAgyCLI ?? (findAgyExecutable(homeDirectory: homeDirectory) != nil)
        if !agyInstalled {
            let stateDB = homeDirectory.appendingPathComponent(
                "Library/Application Support/Antigravity/User/globalStorage/state.vscdb"
            )
            if let email = readEmailFromDesktopStateDB(stateDB) {
                return email
            }
        }

        return nil
    }

    private static func readEmailFromOAuthTokenFile(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let email = normalizedEmail(json["id_token_email"] as? String) {
            return email
        }
        if let email = normalizedEmail(json["email"] as? String) {
            return email
        }
        if let idToken = json["id_token"] as? String,
           let payload = JWT.payload(idToken),
           let email = normalizedEmail(payload["email"] as? String) {
            return email
        }
        return nil
    }

    private static func readEmailFromDesktopStateDB(_ dbURL: URL) -> String? {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        let sql = "SELECT value FROM ItemTable WHERE key = 'antigravityAuthStatus' LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cString = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        let data = Data(bytes: cString, count: Int(sqlite3_column_bytes(stmt, 0)))
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return normalizedEmail(json["email"] as? String)
    }

    private static func normalizedEmail(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.caseInsensitiveCompare("Antigravity") != .orderedSame else {
            return nil
        }
        return trimmed
    }

    func fetchUsage(token: String) async throws -> [UsageGroup] {
        if RateLimiter.shared.isLimited(Self.providerKey) {
            let remaining = RateLimiter.shared.remainingSeconds(Self.providerKey)
            debugLog("[Antigravity] rate limited for \(remaining)s more")
            throw ServiceError.httpError(429)
        }

        // Strategy 1: `agy -p /usage --output-format json` (handles keyring auth + live quota)
        var cliError: Error?
        if let agyPath = Self.findAgyExecutable() {
            do {
                let result = try await fetchViaCLI(executablePath: agyPath)
                RateLimiter.shared.clear(Self.providerKey)
                return result
            } catch {
                debugLog("[Antigravity] agy CLI quota failed: \(error), trying fallbacks")
                cliError = error
            }
        } else {
            debugLog("[Antigravity] agy executable not found in PATH or standard locations")
        }

        // Strategy 2: Local language server (Antigravity desktop IDE / legacy local server)
        // Run Process + waitUntilExit on GCD so it never blocks Swift's cooperative pool.
        let servers = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: discoverAntigravityServers())
            }
        }

        if !servers.isEmpty {
            do {
                let result = try await fetchViaLanguageServer(servers: servers)
                RateLimiter.shared.clear(Self.providerKey)
                return result
            } catch {
                debugLog("[Antigravity] language server failed: \(error), trying cloud models API")
            }
        }

        // Strategy 3: Legacy Cloud OAuth API (~/.gemini/oauth_creds.json)
        if let oauthCreds = try? GoogleOAuthHelper.readOAuthCreds() {
            do {
                var accessToken = try await GoogleOAuthHelper.resolveAccessToken(oauthCreds)
                do {
                    let result = try await fetchViaCloudQuota(accessToken: accessToken)
                    RateLimiter.shared.clear(Self.providerKey)
                    return result
                } catch ServiceError.httpError(let code) where code == 401 || code == 403 {
                    debugLog("[Antigravity] got \(code), force-refreshing token and retrying")
                    guard let refreshToken = oauthCreds.refreshToken else {
                        throw ServiceError.noCredentials(
                            "Antigravity token expired. Run 'agy' to refresh credentials."
                        )
                    }
                    do {
                        accessToken = try await GoogleOAuthHelper.refreshAndPersist(refreshToken: refreshToken)
                    } catch {
                        debugLog("[Antigravity] token refresh failed: \(error)")
                        throw ServiceError.noCredentials(
                            "Antigravity token expired and refresh failed. Run 'agy' to re-authenticate."
                        )
                    }
                    let result = try await fetchViaCloudQuota(accessToken: accessToken)
                    RateLimiter.shared.clear(Self.providerKey)
                    return result
                }
            } catch {
                debugLog("[Antigravity] cloud quota API failed: \(error)")
                throw error
            }
        }

        if let cliError {
            throw cliError
        }
        if servers.isEmpty {
            throw ServiceError.processNotFound(
                "Antigravity CLI not found. Install `agy` or launch the desktop app, then refresh."
            )
        }
        throw ServiceError.processNotFound("Antigravity is running but could not connect to quota API.")
    }

    // MARK: - Strategy 1: agy CLI

    private func fetchViaCLI(executablePath: String) async throws -> [UsageGroup] {
        let result: ProcessRunner.Result? = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let output = ProcessRunner.run(
                    executable: executablePath,
                    arguments: [
                        "-p", "/usage",
                        "--output-format", "json",
                        "--log-file", "/dev/null",
                        "--print-timeout", "15s",
                    ],
                    timeout: 20
                )
                cont.resume(returning: output)
            }
        }

        guard let result else {
            throw ServiceError.processNotFound("Could not launch `agy` CLI.")
        }

        if !result.stdout.isEmpty {
            if result.succeeded {
                return try parseCLIUsageResponse(result.stdout)
            }
            if let error = extractCLIError(from: result.stdout) {
                throw error
            }
        }

        if result.terminationReason != .exit {
            throw ServiceError.processNotFound("`agy -p /usage` timed out.")
        }
        throw ServiceError.processNotFound("`agy -p /usage` exited with status \(result.exitCode). Run `agy` to check sign-in.")
    }

    func parseCLIUsageResponse(_ data: Data) throws -> [UsageGroup] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ServiceError.parseError("Invalid JSON from `agy -p /usage`")
        }

        if let status = json["status"] as? String, status.uppercased() != "SUCCESS" {
            throw extractCLIError(from: json)
                ?? ServiceError.parseError("`agy -p /usage` returned status \(status)")
        }

        let command = json["command"] as? [String: Any]
        let payload = (command?["data"] as? [String: Any])
            ?? (json["data"] as? [String: Any])
            ?? json

        return try parseQuotaSummaryPayload(payload)
    }

    private func extractCLIError(from data: Data) -> ServiceError? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return extractCLIError(from: json)
        }
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return nil }
        return classifyCLIErrorMessage(text)
    }

    private func extractCLIError(from json: [String: Any]) -> ServiceError? {
        let candidates = [
            json["error"] as? String,
            (json["error"] as? [String: Any])?["message"] as? String,
            json["message"] as? String,
            json["response"] as? String,
        ]
        for message in candidates {
            let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                return classifyCLIErrorMessage(trimmed)
            }
        }
        return nil
    }

    private func classifyCLIErrorMessage(_ message: String) -> ServiceError {
        let lower = message.lowercased()
        if lower.contains("not logged in") || lower.contains("sign in") || lower.contains("unauthenticated") || lower.contains("api key") || lower.contains("gemini_api_key") {
            return .noCredentials(message)
        }
        return .parseError(message)
    }

    // MARK: - Strategy 2: Cloud API

    private func fetchViaCloudQuota(accessToken: String) async throws -> [UsageGroup] {
        // Prefer the same quota-summary shape agy uses when available over OAuth.
        do {
            return try await fetchCloudQuotaSummary(accessToken: accessToken)
        } catch {
            debugLog("[Antigravity] cloud retrieveUserQuotaSummary failed: \(error), trying fetchAvailableModels")
        }
        return try await fetchViaCloudModels(accessToken: accessToken)
    }

    private func fetchCloudQuotaSummary(accessToken: String) async throws -> [UsageGroup] {
        let endpoints = [
            "\(Self.codeAssistEndpoint):retrieveUserQuotaSummary",
            "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
        ]

        var lastError: Error = ServiceError.invalidResponse
        for endpoint in endpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("antigravity", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 10
            request.httpBody = "{}".data(using: .utf8)

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw ServiceError.invalidResponse
                }

                if httpResponse.statusCode == 429 {
                    let retryAfterStr = httpResponse.value(forHTTPHeaderField: "Retry-After")
                    let retryAfter: TimeInterval? = retryAfterStr.flatMap { Double($0) }
                    RateLimiter.shared.recordLimit(Self.providerKey, retryAfter: retryAfter)
                    throw ServiceError.httpError(429)
                }

                guard httpResponse.statusCode == 200 else {
                    throw ServiceError.httpError(httpResponse.statusCode)
                }
                return try parseQuotaSummaryResponse(data)
            } catch {
                debugLog("[Antigravity] cloud quota summary at \(endpoint) failed: \(error)")
                lastError = error
            }
        }
        throw lastError
    }

    private func fetchViaCloudModels(accessToken: String) async throws -> [UsageGroup] {
        let endpoints = [
            "https://cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels",
            "https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels",
        ]

        var lastError: Error = ServiceError.invalidResponse

        for endpoint in endpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("antigravity", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 10
            request.httpBody = "{}".data(using: .utf8)

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw ServiceError.invalidResponse
                }

                if httpResponse.statusCode == 429 {
                    let retryAfterStr = httpResponse.value(forHTTPHeaderField: "Retry-After")
                    let retryAfter: TimeInterval? = retryAfterStr.flatMap { Double($0) }
                    RateLimiter.shared.recordLimit(Self.providerKey, retryAfter: retryAfter)
                    throw ServiceError.httpError(429)
                }

                guard httpResponse.statusCode == 200 else {
                    throw ServiceError.httpError(httpResponse.statusCode)
                }

                return try parseCloudModelsResponse(data)
            } catch {
                debugLog("[Antigravity] fetchAvailableModels at \(endpoint) failed: \(error)")
                lastError = error
            }
        }

        throw lastError
    }

    private func parseCloudModelsResponse(_ data: Data) throws -> [UsageGroup] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [String: Any] else {
            throw ServiceError.parseError("Invalid JSON from fetchAvailableModels")
        }

        var allModels: [ModelQuotaEntry] = []
        for (modelId, value) in models {
            guard let model = value as? [String: Any] else { continue }
            if model["isInternal"] as? Bool == true { continue }

            let displayName = (model["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if displayName.isEmpty { continue }

            let label = displayName
            let lowerId = modelId.lowercased()
            if lowerId.contains("chat_") || lowerId.contains("tab_") || lowerId.contains("autocomplete") {
                continue
            }

            guard let quotaInfo = model["quotaInfo"] as? [String: Any] else { continue }
            let remaining: Double
            if let d = quotaInfo["remainingFraction"] as? Double {
                remaining = d
            } else if let i = quotaInfo["remainingFraction"] as? Int {
                remaining = Double(i)
            } else {
                continue
            }

            let resetStr = quotaInfo["resetTime"] as? String
            allModels.append(ModelQuotaEntry(label: label, remainingFraction: remaining, resetTime: resetStr))
        }

        return buildAntigravityUsageGroups(from: allModels)
    }

    // MARK: - Strategy 1: Language Server

    private func fetchViaLanguageServer(servers: [AntigravityServerInfo]) async throws -> [UsageGroup] {
        debugLog("[Antigravity] fetchViaLanguageServer with \(servers.count) servers")

        for (i, server) in servers.enumerated() {
            var portsToTry = server.listeningPorts
            if let ep = server.extensionPort {
                portsToTry.append(contentsOf: [ep + 1, ep + 2, ep, ep + 3, ep + 8, ep + 9, ep + 10])
            }
            portsToTry = Array(Set(portsToTry)).sorted()

            for port in portsToTry {
                debugLog("[Antigravity] trying server[\(i)] pid=\(server.pid) port \(port)...")
                do {
                    let groups = try await fetchQuotaWithTimeout(
                        port: port,
                        csrfToken: server.csrfToken,
                        timeoutSeconds: 3
                    )
                    debugLog("[Antigravity] SUCCESS on port \(port)")
                    return groups
                } catch {
                    debugLog("[Antigravity] port \(port) failed: \(error)")
                    continue
                }
            }
        }

        if servers.isEmpty {
            throw ServiceError.processNotFound("Antigravity is not running. Launch it or run 'agy' to see usage data.")
        }
        throw ServiceError.processNotFound("Antigravity is running but could not connect to language server.")
    }

    private func buildAntigravityUsageGroups(from models: [ModelQuotaEntry]) -> [UsageGroup] {
        enum LSBucket { case geminiPro, geminiFlash, cloud }

        func classifyLSModel(_ label: String) -> LSBucket {
            let lower = label.lowercased()
            if lower.contains("gemini") && lower.contains("pro") { return .geminiPro }
            if lower.contains("gemini") && lower.contains("flash") { return .geminiFlash }
            return .cloud
        }

        var geminiPro: [ModelQuotaEntry] = []
        var geminiFlash: [ModelQuotaEntry] = []
        var cloud: [ModelQuotaEntry] = []

        for model in models {
            switch classifyLSModel(model.label) {
            case .geminiPro: geminiPro.append(model)
            case .geminiFlash: geminiFlash.append(model)
            case .cloud: cloud.append(model)
            }
        }

        var limits: [UsageLimit] = []

        func buildLSLimit(name: String, models: [ModelQuotaEntry]) -> UsageLimit? {
            // Representative: the most constrained model (minimum remaining
            // fraction) — deterministic regardless of dictionary order.
            guard let rep = models.min(by: { $0.remainingFraction < $1.remainingFraction }) else { return nil }
            // Infer the window from the reset time: > 24h out means weekly.
            let isWeekly = rep.resetTime
                .flatMap(TimeFormatter.parseISO8601)
                .map { $0.timeIntervalSinceNow > 24 * 3600 } ?? false
            let windowType: UsageLimit.WindowType = isWeekly ? .weekly : .fiveHour
            let (adjustedUsed, resetAt) = TimeFormatter.resolveWindow(
                percentUsed: 1.0 - rep.remainingFraction,
                resetDateString: rep.resetTime,
                windowSeconds: isWeekly ? TimeFormatter.weeklySeconds : TimeFormatter.fiveHourSeconds
            )
            let modelsStr = models.map(\.label).joined(separator: ", ")
            return UsageLimit(name: name, percentUsed: adjustedUsed, detail: modelsStr, resetAt: resetAt, windowType: windowType)
        }

        if let l = buildLSLimit(name: "Gemini Pro", models: geminiPro) { limits.append(l) }
        if let l = buildLSLimit(name: "Gemini Flash", models: geminiFlash) { limits.append(l) }
        if let l = buildLSLimit(name: "Cloud", models: cloud) { limits.append(l) }

        if limits.isEmpty {
            return [UsageGroup(name: "Antigravity", limits: [
                UsageLimit(name: "Connected", percentUsed: 0, detail: "No quota data", windowType: .unknown)
            ])]
        }

        return [UsageGroup(name: "Antigravity", limits: limits)]
    }

    private struct ModelQuotaEntry {
        let label: String
        let remainingFraction: Double
        let resetTime: String?
    }

    // MARK: - Language Server Quota Fetch

    private func fetchQuotaWithTimeout(port: Int, csrfToken: String, timeoutSeconds: UInt64) async throws -> [UsageGroup] {
        try await withThrowingTaskGroup(of: [UsageGroup].self) { group in
            group.addTask {
                try await self.fetchQuota(port: port, csrfToken: csrfToken)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                throw ServiceError.processNotFound("timeout after \(timeoutSeconds)s")
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func fetchQuota(port: Int, csrfToken: String) async throws -> [UsageGroup] {
        // Primary: same endpoint agy CLI uses (grouped Weekly + 5h limits).
        do {
            let data = try await postLocalLS(
                port: port,
                csrfToken: csrfToken,
                method: "RetrieveUserQuotaSummary",
                body: [:]
            )
            return try parseQuotaSummaryResponse(data)
        } catch {
            debugLog("[Antigravity] RetrieveUserQuotaSummary on port \(port) failed: \(error), trying GetUserStatus")
        }

        let data = try await postLocalLS(
            port: port,
            csrfToken: csrfToken,
            method: "GetUserStatus",
            body: [
                "metadata": ["ideName": "antigravity", "extensionName": "antigravity", "locale": "en"]
            ]
        )
        return try parseLanguageServerResponse(data)
    }

    private func postLocalLS(port: Int, csrfToken: String, method: String, body: [String: Any]) async throws -> Data {
        let url = URL(string: "https://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/\(method)")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        if !csrfToken.isEmpty {
            request.setValue(csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        }
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body.isEmpty
            ? "{}".data(using: .utf8)
            : try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 3

        let (data, response) = try await Self._insecureSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw ServiceError.httpError((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        return data
    }

    // MARK: - Quota Summary Parsing (agy CLI & language server formats)

    func parseQuotaSummaryResponse(_ data: Data) throws -> [UsageGroup] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ServiceError.parseError("Invalid quota summary JSON")
        }

        if let code = json["code"] as? Int, code != 0 {
            let msg = json["message"] as? String ?? "Quota summary API error"
            throw ServiceError.parseError(msg)
        }

        let payload = (json["response"] as? [String: Any])
            ?? (json["summary"] as? [String: Any])
            ?? json

        return try parseQuotaSummaryPayload(payload)
    }

    private func parseQuotaSummaryPayload(_ payload: [String: Any]) throws -> [UsageGroup] {
        guard let groups = payload["groups"] as? [[String: Any]], !groups.isEmpty else {
            throw ServiceError.parseError("Missing quota groups in summary")
        }

        var usageGroups: [UsageGroup] = []
        for group in groups {
            let groupName = (group["name"] as? String ?? group["displayName"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "Quota"
            guard let buckets = group["buckets"] as? [[String: Any]], !buckets.isEmpty else { continue }

            var limits: [UsageLimit] = []
            for bucket in buckets {
                if let limit = parseQuotaSummaryBucket(bucket) {
                    limits.append(limit)
                }
            }
            if !limits.isEmpty {
                usageGroups.append(UsageGroup(name: groupName, limits: limits))
            }
        }

        guard !usageGroups.isEmpty else {
            throw ServiceError.parseError("No usable quota buckets")
        }
        return usageGroups
    }

    private func parseQuotaSummaryBucket(_ bucket: [String: Any]) -> UsageLimit? {
        let bucketId = (bucket["id"] as? String) ?? (bucket["bucketId"] as? String) ?? ""
        let rawName = (bucket["name"] as? String) ?? (bucket["displayName"] as? String) ?? bucketId
        let displayName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !displayName.isEmpty else { return nil }
        if bucket["disabled"] as? Bool == true { return nil }

        guard let remaining = resolveRemainingFraction(from: bucket), remaining.isFinite else { return nil }
        let clampedRemaining = min(max(remaining, 0), 1)

        let resetStr = (bucket["reset_time"] as? String) ?? (bucket["resetTime"] as? String)
        let windowType = resolveWindowType(
            window: bucket["window"] as? String,
            bucketId: bucketId,
            displayName: displayName
        )
        let windowSeconds: Double
        switch windowType {
        case .weekly: windowSeconds = TimeFormatter.weeklySeconds
        case .daily, .perDay: windowSeconds = 86400
        case .monthly: windowSeconds = 30 * 86400
        case .fiveHour, .unknown: windowSeconds = TimeFormatter.fiveHourSeconds
        }

        let (adjustedUsed, resetAt) = TimeFormatter.resolveWindow(
            percentUsed: 1.0 - clampedRemaining,
            resetDateString: resetStr,
            windowSeconds: windowSeconds
        )

        return UsageLimit(
            name: displayName,
            percentUsed: adjustedUsed,
            detail: sanitizeBucketDetail(bucket["description"] as? String),
            resetAt: resetAt,
            windowType: windowType
        )
    }

    private func sanitizeBucketDetail(_ description: String?) -> String? {
        guard let description else { return nil }
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Omit verbose prose that bakes in a countdown ("...will fully refresh in 6 days, 23 hours.")
        // since UsageLimitRow already renders a live ticking countdown from `resetAt`.
        let lower = trimmed.lowercased()
        if lower.contains("refresh in") || lower.contains("reset") {
            return nil
        }
        return trimmed
    }

    private func resolveRemainingFraction(from bucket: [String: Any]) -> Double? {
        if let rf = JSONNumber.double(from: bucket["remaining_fraction"] ?? bucket["remainingFraction"]) {
            return rf
        }
        guard let remaining = bucket["remaining"] as? [String: Any] else { return nil }
        if let rf = JSONNumber.double(from: remaining["remaining_fraction"] ?? remaining["remainingFraction"]) {
            return rf
        }
        if let oneofCase = remaining["case"] as? String, oneofCase == "remainingFraction" {
            return JSONNumber.double(from: remaining["value"])
        }
        return nil
    }

    private func resolveWindowType(window: String?, bucketId: String, displayName: String) -> UsageLimit.WindowType {
        if let window {
            let lower = window.lowercased()
            if lower.contains("week") || lower.contains("7d") { return .weekly }
            if lower.contains("5h") || lower.contains("five") { return .fiveHour }
            if lower.contains("day") || lower.contains("24h") || lower == "1d" { return .daily }
            if lower.contains("month") || lower.contains("30d") { return .monthly }
        }
        return inferWindowType(bucketId: bucketId, displayName: displayName)
    }

    private func inferWindowType(bucketId: String, displayName: String) -> UsageLimit.WindowType {
        let combined = (bucketId + " " + displayName).lowercased()
        if combined.contains("weekly") || combined.contains("7d") || combined.contains("seven day") {
            return .weekly
        }
        if combined.contains("five") || combined.contains("5h") || combined.contains("5-hour") || combined.contains("5 hour") {
            return .fiveHour
        }
        return .fiveHour
    }

    // MARK: - Language Server Response Parsing (GetUserStatus fallback)

    private func parseLanguageServerResponse(_ data: Data) throws -> [UsageGroup] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ServiceError.parseError("Invalid response from Antigravity language server")
        }

        let userStatus = json["userStatus"] as? [String: Any] ?? json
        let cascadeData = userStatus["cascadeModelConfigData"] as? [String: Any] ?? [:]
        let configs = cascadeData["clientModelConfigs"] as? [[String: Any]] ?? []

        var allModels: [ModelQuotaEntry] = []
        for config in configs {
            guard let quotaInfo = config["quotaInfo"] as? [String: Any] else { continue }
            let remaining: Double
            if let d = quotaInfo["remainingFraction"] as? Double ?? quotaInfo["remaining_fraction"] as? Double {
                remaining = d
            } else if let i = quotaInfo["remainingFraction"] as? Int ?? quotaInfo["remaining_fraction"] as? Int {
                remaining = Double(i)
            } else {
                continue
            }
            let label = config["label"] as? String ?? config["modelLabel"] as? String ?? "Unknown"
            let resetStr = quotaInfo["resetTime"] as? String ?? quotaInfo["reset_time"] as? String
            allModels.append(ModelQuotaEntry(label: label, remainingFraction: remaining, resetTime: resetStr))
        }

        var groups = buildAntigravityUsageGroups(from: allModels)
        let creditLimits = parseCredits(userStatus)
        if !creditLimits.isEmpty, let first = groups.first {
            groups = [UsageGroup(name: first.name, limits: first.limits + creditLimits)]
        }
        return groups
    }

    // MARK: - Credits

    private func parseCredits(_ userStatus: [String: Any]) -> [UsageLimit] {
        var credits: [UsageLimit] = []

        if let userTier = userStatus["userTier"] as? [String: Any],
           let availableCredits = userTier["availableCredits"] as? [[String: Any]] {
            for credit in availableCredits {
                if let creditType = credit["creditType"] as? String,
                   let amountStr = credit["creditAmount"] as? String,
                   let amount = Int(amountStr) {
                    let name = creditType
                        .replacingOccurrences(of: "_", with: " ")
                        .capitalized
                        .replacingOccurrences(of: "Google One Ai", with: "Google One AI")
                    credits.append(UsageLimit(
                        name: name,
                        percentUsed: 0,
                        detail: formatCredits(amount) + " remaining",
                        windowType: .unknown
                    ))
                }
            }
        }

        return credits
    }

    private func formatCredits(_ amount: Int) -> String {
        if amount >= 1000 {
            let k = Double(amount) / 1000.0
            return k.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(k))K" : String(format: "%.1fK", k)
        }
        return "\(amount)"
    }

    // MARK: - TLS (localhost self-signed cert)

    private static let _insecureSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config, delegate: InsecureTLSDelegate(), delegateQueue: nil)
    }()
}

/// Allows self-signed TLS certs for localhost connections only.
private class InsecureTLSDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           challenge.protectionSpace.host == "127.0.0.1",
           let trust = challenge.protectionSpace.serverTrust {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }
}
