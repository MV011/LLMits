import Foundation
import SQLite3

/// Last-known-good usage snapshot per account.
///
/// The dashboard hydrates from this on launch so the popover shows the last
/// synced API status immediately, and live countdowns can tick from stored
/// `resetAt` timestamps without waiting for a network round-trip.
///
/// Identity-keyed copies (`identity_snapshots`) keep the last percentages
/// after a CLI account switch, so the Cached roster can show every user
/// that has been fetched on this Mac.
public struct UsageSnapshot: Codable, Equatable, Identifiable {
    public var id: String { "\(provider.rawValue)|\(identity ?? accountID.uuidString)" }
    public var accountID: UUID
    public var provider: Provider
    public var fetchedAt: Date
    public var identity: String?
    public var groups: [UsageGroup]
    public var error: String?

    public init(
        accountID: UUID,
        provider: Provider,
        fetchedAt: Date,
        identity: String?,
        groups: [UsageGroup],
        error: String?
    ) {
        self.accountID = accountID
        self.provider = provider
        self.fetchedAt = fetchedAt
        self.identity = identity
        self.groups = groups
        self.error = error
    }
}

public final class UsageSnapshotStore: @unchecked Sendable {
    public static let shared = UsageSnapshotStore()

    private let dbURL: URL
    private let lock = NSLock()
    private var db: OpaquePointer?

    public init(dbURL: URL? = nil) {
        if let dbURL {
            self.dbURL = dbURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dir = appSupport.appendingPathComponent("LLMits", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.dbURL = dir.appendingPathComponent("usage.sqlite")
        }
        openIfNeeded()
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    public func loadAll() -> [UUID: UsageSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        guard openIfNeeded() else { return [:] }

        let sql = "SELECT payload FROM snapshots;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }

        var result: [UUID: UsageSnapshot] = [:]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cString = sqlite3_column_text(stmt, 0) else { continue }
            let data = Data(bytes: cString, count: Int(sqlite3_column_bytes(stmt, 0)))
            if let snap = try? decoder.decode(UsageSnapshot.self, from: data) {
                result[snap.accountID] = snap
            }
        }
        return result
    }

    public func load(accountID: UUID) -> UsageSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard openIfNeeded() else { return nil }

        let sql = "SELECT payload FROM snapshots WHERE account_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cString = sqlite3_column_text(stmt, 0) else { return nil }
        let data = Data(bytes: cString, count: Int(sqlite3_column_bytes(stmt, 0)))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(UsageSnapshot.self, from: data)
    }

    public func save(_ snapshot: UsageSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        guard openIfNeeded() else { return }
        writeAccountSnapshotUnlocked(snapshot)
        writeIdentitySnapshotUnlocked(snapshot, replace: true)
    }

    public func loadIdentities(providers: [Provider]? = nil) -> [UsageSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        guard openIfNeeded() else { return [] }

        let sql = "SELECT payload FROM identity_snapshots;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var result: [UsageSnapshot] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let snap = decodePayload(stmt, column: 0) {
                result.append(snap)
            }
        }
        if let providers {
            let allowed = Set(providers)
            result = result.filter { allowed.contains($0.provider) }
        }
        return result
    }

    public func loadIdentity(provider: Provider, identity: String) -> UsageSnapshot? {
        let trimmed = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard openIfNeeded() else { return nil }

        let sql = "SELECT payload FROM identity_snapshots WHERE provider = ? AND LOWER(identity) = LOWER(?) LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, provider.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, trimmed, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodePayload(stmt, column: 0)
    }

    public func deleteIdentity(provider: Provider, identity: String) {
        lock.lock()
        defer { lock.unlock() }
        guard openIfNeeded() else { return }
        let sql = "DELETE FROM identity_snapshots WHERE provider = ? AND identity = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, provider.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, identity, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    func delete(accountID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard openIfNeeded() else { return }
        let sql = "DELETE FROM snapshots WHERE account_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_step(stmt)
    }

    @discardableResult
    private func openIfNeeded() -> Bool {
        if db != nil { return true }
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(dbURL.path, &db, flags, nil) != SQLITE_OK {
            debugLog("[Snapshot] open failed: \(dbURL.path)")
            if let db { sqlite3_close(db) }
            db = nil
            return false
        }
        let schema = """
        CREATE TABLE IF NOT EXISTS snapshots (
            account_id TEXT PRIMARY KEY,
            provider TEXT NOT NULL,
            fetched_at REAL NOT NULL,
            payload TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS identity_snapshots (
            provider TEXT NOT NULL,
            identity TEXT NOT NULL,
            account_id TEXT,
            fetched_at REAL NOT NULL,
            payload TEXT NOT NULL,
            PRIMARY KEY (provider, identity)
        );
        """
        if sqlite3_exec(db, schema, nil, nil, nil) != SQLITE_OK {
            debugLog("[Snapshot] schema failed")
            return false
        }
        backfillIdentitiesUnlocked()
        return true
    }

    private func writeAccountSnapshotUnlocked(_ snapshot: UsageSnapshot) {
        guard let json = encode(snapshot) else { return }
        let sql = """
        INSERT INTO snapshots (account_id, provider, fetched_at, payload)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(account_id) DO UPDATE SET
            provider = excluded.provider,
            fetched_at = excluded.fetched_at,
            payload = excluded.payload;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, snapshot.accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, snapshot.provider.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 3, snapshot.fetchedAt.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 4, json, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            debugLog("[Snapshot] save failed: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    /// Persist last-known-good usage for this CLI identity. Failed fetches or
    /// empty groups must never overwrite a roster row (an error right after an
    /// account switch would otherwise stamp the previous account's percentages
    /// onto the new identity).
    private func writeIdentitySnapshotUnlocked(_ snapshot: UsageSnapshot, replace: Bool) {
        guard let identity = snapshot.identity?.trimmingCharacters(in: .whitespacesAndNewlines),
              !identity.isEmpty else { return }
        guard snapshot.error == nil, !snapshot.groups.isEmpty else { return }
        guard let json = encode(snapshot) else { return }

        let sql: String
        if replace {
            sql = """
            INSERT INTO identity_snapshots (provider, identity, account_id, fetched_at, payload)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(provider, identity) DO UPDATE SET
                account_id = excluded.account_id,
                fetched_at = excluded.fetched_at,
                payload = excluded.payload;
            """
        } else {
            sql = """
            INSERT OR IGNORE INTO identity_snapshots (provider, identity, account_id, fetched_at, payload)
            VALUES (?, ?, ?, ?, ?);
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, snapshot.provider.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, identity, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, snapshot.accountID.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 4, snapshot.fetchedAt.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 5, json, -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) != SQLITE_DONE {
            debugLog("[Snapshot] identity save failed: \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private func backfillIdentitiesUnlocked() {
        let sql = "SELECT payload FROM snapshots;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let snap = decodePayload(stmt, column: 0) {
                writeIdentitySnapshotUnlocked(snap, replace: false)
            }
        }
    }

    private func encode(_ snapshot: UsageSnapshot) -> String? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func decodePayload(_ stmt: OpaquePointer?, column: Int32) -> UsageSnapshot? {
        guard let stmt, let cString = sqlite3_column_text(stmt, column) else { return nil }
        let data = Data(bytes: cString, count: Int(sqlite3_column_bytes(stmt, column)))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(UsageSnapshot.self, from: data)
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
