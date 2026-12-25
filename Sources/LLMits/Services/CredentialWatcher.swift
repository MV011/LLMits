import Foundation

/// Watches the CLI credential locations and fires a debounced callback when the
/// credentials actually change — e.g. the user re-logs into Grok or switches
/// Claude accounts while the app is running — so the dashboard refreshes
/// immediately instead of waiting for the next timer tick.
///
/// Two layers of noise suppression, because these directories see plenty of
/// unrelated writes (Claude Code session files in ~/.claude, Cursor state in
/// globalStorage):
/// 1. Filesystem events are debounced and throttled.
/// 2. On each debounced event a credential *fingerprint* (file mtimes, account
///    email, Cursor token hash) is compared — the callback only fires when the
///    fingerprint differs, so directory churn never causes spurious refreshes.
///
/// Credential files are atomically replaced on login (write-to-temp + rename),
/// which breaks per-file vnode watching, so containing directories are watched.
final class CredentialWatcher {
    private var sources: [DispatchSourceFileSystemObject] = []
    /// Dedicated vnode source for ~/.claude.json (which lives in $HOME rather
    /// than ~/.claude). Re-attached automatically when Claude Code replaces
    /// the file atomically via rename/delete.
    private var claudeConfigSource: DispatchSourceFileSystemObject?
    /// Paths of directories with a live dispatch source — used to pick up
    /// directories that only appear later (e.g. ~/.grok on first login).
    private var watchedPaths: Set<String> = []
    private var debounceWorkItem: DispatchWorkItem?
    private var lastFingerprint: String?
    private var lastFired: Date?
    /// Memoized heavy fingerprint parts, keyed by file mtime+size — stat is
    /// cheap, parsing a multi-MB JSON / spawning sqlite3 is not.
    private var lastClaudeConfigStamp: (mtime: TimeInterval, size: Int)?
    private var lastClaudeIdentity: String?
    private var lastCursorDBStamp: (mtime: TimeInterval, size: Int)?
    private var lastCursorIdentity: String?
    private let queue = DispatchQueue(label: "llmits.credential-watcher", qos: .utility)
    private let onChange: () -> Void

    private let debounceInterval: TimeInterval = 3
    /// Minimum spacing between callbacks, regardless of event volume.
    private let minFireInterval: TimeInterval = 30

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    private static var watchDirectories: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent(".claude"),                // Claude Code credentials fallback
            home.appendingPathComponent(".grok"),                  // Grok CLI auth.json
            home.appendingPathComponent(".codex"),                 // Codex CLI auth.json
            home.appendingPathComponent(".gemini"),                // Gemini/Antigravity oauth_creds.json + unified marker
            home.appendingPathComponent(".gemini/antigravity-cli"), // agy CLI OAuth tokens
            home.appendingPathComponent(
                "Library/Application Support/Antigravity"          // Antigravity CLI/app credential-user-scope
            ),
            home.appendingPathComponent(".kimi-code/credentials"), // Kimi Code kimi-code.json
            home.appendingPathComponent(
                "Library/Application Support/Cursor/User/globalStorage"  // Cursor state.vscdb
            ),
        ]
    }

    func start() {
        guard sources.isEmpty && claudeConfigSource == nil else { return }

        queue.async { [weak self] in
            guard let self else { return }
            self.lastFingerprint = self.credentialFingerprint()
            self.watchClaudeConfigIfNeeded()
        }

        for dir in Self.watchDirectories {
            watchDirectory(dir)
        }
    }

    func stop() {
        sources.forEach { $0.cancel() }
        sources.removeAll()
        watchedPaths.removeAll()
        claudeConfigSource?.cancel()
        claudeConfigSource = nil
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
    }

    private func watchClaudeConfigIfNeeded() {
        guard claudeConfigSource == nil else { return }
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude.json").path
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = source.data
            if flags.contains(.delete) || flags.contains(.rename) {
                source.cancel()
                if self.claudeConfigSource === source {
                    self.claudeConfigSource = nil
                }
            }
            self.scheduleCheck()
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        claudeConfigSource = source
        debugLog("[CredentialWatcher] watching \(path)")
    }

    private func watchDirectory(_ dir: URL) {
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.scheduleCheck()
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        sources.append(source)
        watchedPaths.insert(dir.path)
        debugLog("[CredentialWatcher] watching \(dir.path)")
    }

    /// Directories that didn't exist at start() (e.g. ~/.grok before the
    /// first Grok login) get picked up here — open() is cheap.
    private func watchNewDirectories() {
        for dir in Self.watchDirectories where !watchedPaths.contains(dir.path) {
            watchDirectory(dir)
        }
    }

    private func scheduleCheck() {
        debounceWorkItem?.cancel()

        var delay = debounceInterval
        if let last = lastFired {
            let sinceLast = Date().timeIntervalSince(last)
            if sinceLast < minFireInterval {
                delay = max(delay, minFireInterval - sinceLast)
            }
        }

        let work = DispatchWorkItem { [weak self] in
            self?.checkForCredentialChange()
        }
        debounceWorkItem = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func checkForCredentialChange() {
        // Pick up credential directories (and replaced ~/.claude.json) that appeared since the last check.
        watchNewDirectories()
        watchClaudeConfigIfNeeded()
        let fingerprint = credentialFingerprint()
        guard fingerprint != lastFingerprint else { return }
        lastFingerprint = fingerprint
        lastFired = Date()
        debugLog("[CredentialWatcher] credential change detected, notifying")
        onChange()
    }

    // MARK: - Fingerprint

    /// Compact per-process snapshot of the credential state across providers.
    /// Only compared for equality — never persisted, never logged.
    private func credentialFingerprint() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var parts: [String] = []

        // File-based credentials: mtime + size is enough — a login/refresh
        // always rewrites the file.
        let credentialFiles = [
            ".grok/auth.json",
            ".codex/auth.json",
            ".gemini/oauth_creds.json",
            ".gemini/google_accounts.json",
            ".gemini/antigravity-unified-session",
            ".gemini/antigravity-cli/antigravity-oauth-token-unified",
            ".gemini/antigravity-cli/antigravity-oauth-token",
            "Library/Application Support/Antigravity/credential-user-scope",
            ".claude/.credentials.json",
            ".claude/credentials.json",
            ".kimi-code/credentials/kimi-code.json",
        ]
        for rel in credentialFiles {
            let path = home.appendingPathComponent(rel).path
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path) {
                let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                parts.append("\(rel):\(mtime):\(size)")
            }
        }

        // Claude Code on macOS keeps its OAuth credential in the Keychain (no
        // file to stat) — the visible account-switch signal is oauthAccount in
        // ~/.claude.json. That file churns for other reasons, so extract just
        // the account identity rather than using its mtime. The parse is
        // multi-MB, so skip it while mtime+size match the last check.
        let claudeConfig = home.appendingPathComponent(".claude.json")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: claudeConfig.path) {
            let stamp = (mtime: (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                         size: (attrs[.size] as? NSNumber)?.intValue ?? 0)
            if let last = lastClaudeConfigStamp, last.mtime == stamp.mtime, last.size == stamp.size {
                if let identity = lastClaudeIdentity {
                    parts.append("claude:\(identity)")
                }
            } else {
                lastClaudeConfigStamp = stamp
                lastClaudeIdentity = nil
                if let data = try? Data(contentsOf: claudeConfig),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let account = json["oauthAccount"] as? [String: Any] {
                    let identity = (account["emailAddress"] as? String)
                        ?? (account["accountUuid"] as? String)
                        ?? ""
                    parts.append("claude:\(identity)")
                    lastClaudeIdentity = identity
                }
            }
        } else {
            lastClaudeConfigStamp = nil
            lastClaudeIdentity = nil
        }

        // Cursor's state.vscdb changes constantly while the IDE runs — only
        // the auth tokens inside it matter, so don't spawn sqlite3 while
        // mtime+size match the last check. hashValue is stable within a
        // process run, which is all an equality check needs.
        let cursorDB = home.appendingPathComponent(
            "Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cursorDB.path) {
            let stamp = (mtime: (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                         size: (attrs[.size] as? NSNumber)?.intValue ?? 0)
            if let last = lastCursorDBStamp, last.mtime == stamp.mtime, last.size == stamp.size {
                if let identity = lastCursorIdentity {
                    parts.append(identity)
                }
            } else {
                lastCursorDBStamp = stamp
                lastCursorIdentity = nil
                if let session = CursorCredentials.readIDESession() {
                    let identity = "cursor:\(session.userId):\(session.jwt.hashValue)"
                    parts.append(identity)
                    lastCursorIdentity = identity
                }
            }
        } else {
            lastCursorDBStamp = nil
            lastCursorIdentity = nil
        }

        return parts.joined(separator: "|")
    }
}
