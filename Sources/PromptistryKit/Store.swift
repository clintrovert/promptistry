import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct Prompt: Sendable, Identifiable, Hashable {
    public let id: Int64
    public let tool: String
    public let text: String
    public let firstSeen: Date
    public let lastSeen: Date
    public let occurrences: Int
    public let project: String?
    public let session: String?
}

public struct NewPrompt: Sendable {
    public let tool: String
    public let text: String
    public let timestamp: Date
    public let project: String?
    public let session: String?
    public init(tool: String, text: String, timestamp: Date, project: String?, session: String?) {
        self.tool = tool; self.text = text; self.timestamp = timestamp
        self.project = project; self.session = session
    }
}

/// Encrypted prompt store. SQLite (with FTS5) lives entirely in memory and is
/// persisted as one AES-GCM blob — plaintext never touches disk.
/// Not thread-safe: callers serialize access (the app uses one queue).
public final class Store {
    private var db: OpaquePointer?
    private let url: URL
    private let keyProvider: KeyProvider
    private(set) public var dirty = false

    public init(url: URL = PromptistryPaths.store, keyProvider: KeyProvider) throws {
        self.url = url
        self.keyProvider = keyProvider
        guard sqlite3_open(":memory:", &db) == SQLITE_OK else {
            throw PromptistryError.sqlite("cannot open in-memory db")
        }
        if FileManager.default.fileExists(atPath: url.path) {
            let blob = try Data(contentsOf: url)
            do {
                let plain = try StoreCrypto.open(blob, key: try keyProvider.key())
                try deserialize(plain)
            } catch let e as CryptoKitError {
                // Key rotated (e.g. an old keychain ACL became unreachable and
                // was replaced). The store is derived data: preserve the old
                // blob for forensics and rebuild from the tools' logs.
                let backup = url.appendingPathExtension("undecryptable-\(Int(Date().timeIntervalSince1970))")
                try? FileManager.default.moveItem(at: url, to: backup)
                _ = e
            }
        }
        try migrate()
    }

    deinit { sqlite3_close(db) }

    // MARK: - Persistence

    private func deserialize(_ data: Data) throws {
        let n = sqlite3_uint64(data.count)
        guard let buf = sqlite3_malloc64(n) else { throw PromptistryError.sqlite("malloc failed") }
        _ = data.withUnsafeBytes { memcpy(buf, $0.baseAddress!, data.count) }
        let rc = sqlite3_deserialize(db, "main", buf.assumingMemoryBound(to: UInt8.self),
                                     sqlite3_int64(n), sqlite3_int64(n),
                                     UInt32(SQLITE_DESERIALIZE_FREEONCLOSE | SQLITE_DESERIALIZE_RESIZEABLE))
        guard rc == SQLITE_OK else { throw PromptistryError.sqlite("deserialize rc=\(rc)") }
    }

    /// Serialize, encrypt, write atomically (tmp + rename). No-op when clean.
    public func flush() throws {
        guard dirty else { return }
        var size: sqlite3_int64 = 0
        guard let raw = sqlite3_serialize(db, "main", &size, 0) else {
            throw PromptistryError.sqlite("serialize failed")
        }
        defer { sqlite3_free(raw) }
        let plain = Data(bytes: raw, count: Int(size))
        let blob = try StoreCrypto.seal(plain, key: try keyProvider.key())
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let tmp = url.appendingPathExtension("tmp.\(ProcessInfo.processInfo.processIdentifier)")
        try blob.write(to: tmp, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        dirty = false
    }

    // MARK: - Schema

    private func migrate() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS prompts(
            id INTEGER PRIMARY KEY,
            tool TEXT NOT NULL,
            text TEXT NOT NULL,
            hash TEXT NOT NULL UNIQUE,
            first_ts REAL NOT NULL,
            last_ts REAL NOT NULL,
            occurrences INTEGER NOT NULL DEFAULT 1,
            project TEXT,
            session TEXT
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS prompts_fts USING fts5(
            text, content='prompts', content_rowid='id', tokenize='unicode61'
        );
        CREATE TRIGGER IF NOT EXISTS prompts_ai AFTER INSERT ON prompts BEGIN
            INSERT INTO prompts_fts(rowid, text) VALUES (new.id, new.text);
        END;
        CREATE TRIGGER IF NOT EXISTS prompts_ad AFTER DELETE ON prompts BEGIN
            INSERT INTO prompts_fts(prompts_fts, rowid, text) VALUES ('delete', old.id, old.text);
        END;
        CREATE TABLE IF NOT EXISTS sources(
            path TEXT PRIMARY KEY,
            inode INTEGER NOT NULL,
            offset INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
        CREATE INDEX IF NOT EXISTS idx_prompts_tool ON prompts(tool, last_ts DESC);
        """)
    }

    // MARK: - Writes

    /// Insert with content-hash dedup. Returns true when a new row was created,
    /// false when an existing prompt's occurrence count was bumped.
    @discardableResult
    public func insert(_ p: NewPrompt) throws -> Bool {
        let normalized = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }
        let hash = Hashing.sha256("\(p.tool)\n\(normalized)")
        let ts = p.timestamp.timeIntervalSince1970

        let update = try prepare("""
            UPDATE prompts SET occurrences = occurrences + 1,
                last_ts = MAX(last_ts, ?), first_ts = MIN(first_ts, ?)
            WHERE hash = ?
            """)
        defer { sqlite3_finalize(update) }
        sqlite3_bind_double(update, 1, ts)
        sqlite3_bind_double(update, 2, ts)
        bindText(update, 3, hash)
        guard sqlite3_step(update) == SQLITE_DONE else { throw stepError() }
        if sqlite3_changes(db) > 0 { dirty = true; return false }

        let insert = try prepare("""
            INSERT INTO prompts(tool, text, hash, first_ts, last_ts, project, session)
            VALUES (?,?,?,?,?,?,?)
            """)
        defer { sqlite3_finalize(insert) }
        bindText(insert, 1, p.tool)
        bindText(insert, 2, normalized)
        bindText(insert, 3, hash)
        sqlite3_bind_double(insert, 4, ts)
        sqlite3_bind_double(insert, 5, ts)
        bindText(insert, 6, p.project)
        bindText(insert, 7, p.session)
        guard sqlite3_step(insert) == SQLITE_DONE else { throw stepError() }
        dirty = true
        return true
    }

    // MARK: - Source offsets (incremental tailing)

    public func offset(path: String, inode: UInt64) throws -> Int64 {
        let stmt = try prepare("SELECT inode, offset FROM sources WHERE path = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, path)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        let storedInode = UInt64(bitPattern: sqlite3_column_int64(stmt, 0))
        // Rotated/replaced file: start over.
        return storedInode == inode ? sqlite3_column_int64(stmt, 1) : 0
    }

    public func setOffset(path: String, inode: UInt64, offset: Int64) throws {
        let stmt = try prepare("INSERT OR REPLACE INTO sources(path, inode, offset) VALUES (?,?,?)")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, path)
        sqlite3_bind_int64(stmt, 2, Int64(bitPattern: inode))
        sqlite3_bind_int64(stmt, 3, offset)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw stepError() }
        dirty = true
    }

    // MARK: - Meta

    public func meta(_ key: String) throws -> String? {
        let stmt = try prepare("SELECT value FROM meta WHERE key = ?")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnText(stmt, 0)
    }

    public func setMeta(_ key: String, _ value: String) throws {
        let stmt = try prepare("INSERT OR REPLACE INTO meta(key, value) VALUES (?,?)")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        bindText(stmt, 2, value)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw stepError() }
        dirty = true
    }

    // MARK: - Reads

    /// Empty query = most recent prompts. Otherwise FTS5 prefix search, with a
    /// LIKE fallback for queries FTS can't parse.
    public func search(_ query: String, tool: String? = nil, limit: Int = 50) throws -> [Prompt] {
        let q = query.trimmingCharacters(in: .whitespaces)
        var sql: String
        var binds: [String] = []
        if q.isEmpty {
            sql = "SELECT id,tool,text,first_ts,last_ts,occurrences,project,session FROM prompts"
            if let tool { sql += " WHERE tool = ?"; binds.append(tool) }
            sql += " ORDER BY last_ts DESC LIMIT \(limit)"
        } else {
            let ftsQuery = q.split(separator: " ")
                .map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"*" }
                .joined(separator: " ")
            sql = """
                SELECT p.id,p.tool,p.text,p.first_ts,p.last_ts,p.occurrences,p.project,p.session
                FROM prompts_fts f JOIN prompts p ON p.id = f.rowid
                WHERE prompts_fts MATCH ?
                """
            binds.append(ftsQuery)
            if let tool { sql += " AND p.tool = ?"; binds.append(tool) }
            sql += " ORDER BY rank LIMIT \(limit)"
        }
        do {
            return try runPromptQuery(sql, binds: binds)
        } catch {
            // FTS parse failure (odd punctuation) → LIKE fallback.
            var fallback = """
                SELECT id,tool,text,first_ts,last_ts,occurrences,project,session
                FROM prompts WHERE text LIKE ? ESCAPE '\\'
                """
            let escaped = q.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            var fbBinds = ["%\(escaped)%"]
            if let tool { fallback += " AND tool = ?"; fbBinds.append(tool) }
            fallback += " ORDER BY last_ts DESC LIMIT \(limit)"
            return try runPromptQuery(fallback, binds: fbBinds)
        }
    }

    public func tools() throws -> [(tool: String, count: Int)] {
        let stmt = try prepare("SELECT tool, COUNT(*) FROM prompts GROUP BY tool ORDER BY tool")
        defer { sqlite3_finalize(stmt) }
        var out: [(String, Int)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((columnText(stmt, 0) ?? "", Int(sqlite3_column_int64(stmt, 1))))
        }
        return out
    }

    public func count() throws -> Int {
        let stmt = try prepare("SELECT COUNT(*) FROM prompts")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: - Helpers

    private func runPromptQuery(_ sql: String, binds: [String]) throws -> [Prompt] {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        for (i, b) in binds.enumerated() { bindText(stmt, Int32(i + 1), b) }
        var out: [Prompt] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw stepError() }
            out.append(Prompt(
                id: sqlite3_column_int64(stmt, 0),
                tool: columnText(stmt, 1) ?? "",
                text: columnText(stmt, 2) ?? "",
                firstSeen: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
                lastSeen: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)),
                occurrences: Int(sqlite3_column_int64(stmt, 5)),
                project: columnText(stmt, 6),
                session: columnText(stmt, 7)))
        }
        return out
    }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw PromptistryError.sqlite(msg)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw PromptistryError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    private func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard let c = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: c)
    }

    private func stepError() -> PromptistryError {
        .sqlite(String(cString: sqlite3_errmsg(db)))
    }
}

import CryptoKit
enum Hashing {
    static func sha256(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
