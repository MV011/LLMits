import Foundation

/// A Cursor account session. Grok Build and the Cursor IDE sign in to the same
/// account system, so a session from either one reads the same plan.
struct CursorSession: Equatable {
    let jwt: String
    let userId: String
    let email: String?

    init?(jwt: String, email: String? = nil) {
        // sub looks like "auth0|user_…" or "google-oauth2|user_…".
        guard let sub = JWT.payload(jwt)?["sub"] as? String,
              let userId = sub.split(separator: "|").last.map(String.init) else { return nil }
        self.jwt = jwt
        self.userId = userId
        self.email = email
    }

    func isExpired(at now: Date) -> Bool {
        JWT.expiry(jwt).map { $0 <= now } ?? false
    }
}

/// Finds local Cursor account sessions. Reads only: Grok and the IDE renew
/// their own sessions, and `CredentialWatcher` picks up the change.
enum CursorCredentials {
    /// Unexpired sessions to try, Grok Build's first.
    static func sessions() async -> [CursorSession] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: usable(grok: readGrokSession(), ide: readIDESession(), now: Date()))
            }
        }
    }

    static func usable(grok: CursorSession?, ide: CursorSession?, now: Date) -> [CursorSession] {
        [grok, ide].compactMap { $0 }.filter { !$0.isExpired(at: now) }
    }

    /// Email for `session`. Grok's file has none, so borrow the IDE's cached one
    /// when both are signed in to the same user (even if the IDE's has expired).
    static func identity(grok: CursorSession?, ide: CursorSession?, now: Date) -> String? {
        guard let session = usable(grok: grok, ide: ide, now: now).first ?? grok ?? ide else { return nil }
        if let email = session.email { return email }
        return ide?.userId == session.userId ? (ide?.email ?? session.userId) : session.userId
    }

    static func currentIdentity() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: identity(grok: readGrokSession(), ide: readIDESession(), now: Date()))
            }
        }
    }

    // MARK: - Grok Build

    private static func readGrokSession() -> CursorSession? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok/auth.json")
        return (try? Data(contentsOf: url)).flatMap(grokSession(fromAuthJSON:))
    }

    /// auth.json maps an issuer to a credential. Only `cursor::session` carries
    /// the shared plan; `https://auth.x.ai::…` entries are left over from the
    /// separate Grok sign-in and no longer work for usage.
    static func grokSession(fromAuthJSON data: Data) -> CursorSession? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entry = json["cursor::session"] as? [String: Any],
              let jwt = entry["key"] as? String else { return nil }
        return CursorSession(jwt: jwt, email: entry["email"] as? String)
    }

    // MARK: - Cursor IDE

    /// Also used by CredentialWatcher to fingerprint the IDE session.
    static func readIDESession() -> CursorSession? {
        let dbPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
            .path
        guard FileManager.default.fileExists(atPath: dbPath) else { return nil }

        // Read-only URI + busy timeout: state.vscdb is live while Cursor runs.
        // Pass .timeout and SQL as separate argv entries. A single multiline
        // argument containing a dot-command makes sqlite3 exit 0 with empty
        // stdout, so auto-discovery silently fails ("not logged in").
        guard let output = ProcessRunner.captureOutput(
            executable: "/usr/bin/sqlite3",
            arguments: [
                "file:\(dbPath)?mode=ro",
                ".timeout 1000",
                "SELECT key, value FROM ItemTable WHERE key IN ('cursorAuth/accessToken', 'cursorAuth/refreshToken', 'cursorAuth/cachedEmail');"
            ]
        ) else { return nil }

        var values: [String: String] = [:]
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "|", maxSplits: 1)
            guard parts.count == 2 else { continue }
            values[String(parts[0])] = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let email = values["cursorAuth/cachedEmail"].flatMap { $0.isEmpty ? nil : $0 }
        // Prefer the refresh token: it lives longer and is accepted for reads.
        return [values["cursorAuth/refreshToken"], values["cursorAuth/accessToken"]]
            .compactMap { $0 }
            .lazy
            .compactMap { CursorSession(jwt: $0, email: email) }
            .first
    }
}
