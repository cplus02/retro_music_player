// SPDX-License-Identifier: GPL-3.0-or-later
// Per-song preferences (tempo, loop mode, standard override and playback
// source), remembered across launches.
//
// Storage is the system SQLite (no third-party code) under
// `~/Library/Application Support/MIDIPlayer/song_prefs.sqlite`. A song is
// identified by the SHA-256 of its file content, so renaming or moving the
// file keeps its settings; a path + size + mtime table caches the hash so an
// unchanged file is never re-read. The schema carries a nullable `transpose`
// column for later features; the v4 `playback_source` column supersedes the
// reserved v1 `preferred_backend` column (legacy values are copied across
// on migration).

import MidiEngineKit
import CryptoKit
import Foundation
import SQLite3

public final class SongPreferencesStore: @unchecked Sendable {
    /// Schema version stored in `PRAGMA user_version`.
    public static let schemaVersion: Int32 = 4
    /// Tempo within this distance of 1.0 counts as "default" (nothing stored).
    public static let defaultTempoTolerance = 0.001

    private var db: OpaquePointer?
    private let lock = NSLock()

    /// Opens (creating if needed) the database at `url`. Pass `nil` for an
    /// in-memory database (tests, or when the file cannot be opened: memory
    /// is never remembered across launches but the app keeps working).
    public init(url: URL?) throws {
        let path: String
        if let url {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            path = url.path
        } else {
            path = ":memory:"
        }
        guard
            sqlite3_open_v2(
                path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil
            ) == SQLITE_OK
        else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(db)
            db = nil
            throw StoreError.sqlite(message)
        }
        do {
            try exec("PRAGMA busy_timeout=3000;")
            if url != nil { try exec("PRAGMA journal_mode=WAL;") }
            try migrate()
        } catch {
            sqlite3_close(db)
            db = nil
            throw error
        }
    }
    /// Degraded store: no database behind it. `degraded: true` is the only
    /// accepted value; reads return nothing and writes throw
    /// `StoreError.unavailable` (see `isDegraded`).
    init(degraded: Bool) {
        precondition(degraded)
        db = nil
    }

    /// True when this store has no database behind it (degraded mode):
    /// per-song settings are not remembered for this launch.
    public var isDegraded: Bool { db == nil }

    deinit { sqlite3_close(db) }

    public enum StoreError: Error, Equatable, LocalizedError {
        case sqlite(String)
        case unreadable(String)

        /// No database behind this store (degraded mode, see `isDegraded`):
        /// reads degrade to no-value, writes throw this.
        case unavailable
        public var errorDescription: String? {
            switch self {
            case .sqlite(let message):
                return message
            case .unreadable(let path):
                return L10n.tr("ui.e8d81c3bb2", "\(path)")
            case .unavailable:
                return L10n.tr("ui.b244d7bb71")
            }
        }
    }

    /// The app's database in Application Support (in-memory when it cannot
    /// be opened, so per-song settings simply do not persist).
    public static func standard() -> SongPreferencesStore {
        let url =
            AppPaths.applicationSupportDirectory
            .appendingPathComponent("MIDIPlayer/song_prefs.sqlite")
        if let store = try? SongPreferencesStore(url: url) { return store }
        return inMemory()
    }

    /// In-memory database (tests/headless use, and the fallback above).
    /// Opening `:memory:` touches no filesystem; if SQLite refuses even
    /// that, returns a degraded store (`isDegraded`) instead of trapping:
    /// reads return nothing and writes throw `StoreError.unavailable`.
    public static func inMemory() -> SongPreferencesStore {
        (try? SongPreferencesStore(url: nil)) ?? SongPreferencesStore(degraded: true)
    }

    // MARK: - Public API

    /// Content fingerprint of `url` (cached by path + size + mtime).
    public func fingerprint(of url: URL) throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        lock.lock()
        defer { lock.unlock() }
        if let cached = try cachedHash(path: url.path, size: size, mtime: mtime) {
            return cached
        }
        let hash = try Self.sha256(of: url)
        try run(
            """
            INSERT INTO file_fingerprints(path, size, mtime, content_hash)
            VALUES(?1, ?2, ?3, ?4)
            ON CONFLICT(path) DO UPDATE SET size=?2, mtime=?3, content_hash=?4;
            """
        ) { stmt in
            Self.bind(stmt, 1, url.path)
            sqlite3_bind_int64(stmt, 2, size)
            sqlite3_bind_double(stmt, 3, mtime)
            Self.bind(stmt, 4, hash)
        }
        return hash
    }

    /// The remembered tempo for `url`, or nil when none is stored.
    public func tempoScale(for url: URL) -> Double? {
        guard let hash = try? fingerprint(of: url) else { return nil }
        return tempoScale(forHash: hash)
    }

    public func tempoScale(forHash hash: String) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return try? queryDouble(
            "SELECT tempo_scale FROM song_prefs WHERE content_hash=?1;"
        ) { Self.bind($0, 1, hash) }
    }

    /// Remembers `value` for `url`. A value equal to 1.0 clears the memory
    /// (and removes the row when nothing else is stored in it).
    public func setTempoScale(_ value: Double, for url: URL) throws {
        let hash = try fingerprint(of: url)
        try setTempoScale(value, forHash: hash, path: url.path)
    }

    public func setTempoScale(_ value: Double, forHash hash: String, path: String? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        if abs(value - 1.0) < Self.defaultTempoTolerance {
            try clearTempoLocked(hash: hash)
            return
        }
        try run(
            """
            INSERT INTO song_prefs(content_hash, tempo_scale, last_path, updated_at)
            VALUES(?1, ?2, ?3, ?4)
            ON CONFLICT(content_hash) DO UPDATE SET
                tempo_scale=?2, last_path=COALESCE(?3, last_path), updated_at=?4;
            """
        ) { stmt in
            Self.bind(stmt, 1, hash)
            sqlite3_bind_double(stmt, 2, value)
            if let path { Self.bind(stmt, 3, path) } else { sqlite3_bind_null(stmt, 3) }
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        }
    }

    /// Forgets the tempo of `url` (back to the default 1.0×).
    public func clearTempo(for url: URL) throws {
        let hash = try fingerprint(of: url)
        lock.lock()
        defer { lock.unlock() }
        try clearTempoLocked(hash: hash)
    }

    // MARK: - Per-song loop mode

    /// NULL means no preference, zero means infinite, positive counts are full rounds.
    public func loopMode(for url: URL) -> LoopMode? {
        guard let hash = try? fingerprint(of: url) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        var mode: LoopMode?
        _ = try? query(
            "SELECT loop_count FROM song_prefs WHERE content_hash=?1;",
            bind: { Self.bind($0, 1, hash) }
        ) { stmt in
            guard sqlite3_column_type(stmt, 0) == SQLITE_INTEGER else { return }
            let count = Int(sqlite3_column_int64(stmt, 0))
            guard count >= 0 else { return }
            mode = count == 0 ? .infinite : .count(count, fadeOutSeconds: 0)
        }
        return mode
    }

    /// Remembers infinite or counted playback without a fade. Off clears the preference.
    public func setLoopMode(_ mode: LoopMode, for url: URL) throws {
        let hash = try fingerprint(of: url)
        lock.lock()
        defer { lock.unlock() }
        let count: Int
        switch mode {
        case .off:
            try run("UPDATE song_prefs SET loop_count=NULL, updated_at=?2 WHERE content_hash=?1;") {
                Self.bind($0, 1, hash)
                sqlite3_bind_double($0, 2, Date().timeIntervalSince1970)
            }
            try deleteEmptyRowLocked(hash: hash)
            return
        case .infinite:
            count = 0
        case .count(let rounds, let fade):
            guard rounds >= 1, fade == 0 else { throw CocoaError(.coderInvalidValue) }
            count = rounds
        }
        try run(
            """
            INSERT INTO song_prefs(content_hash, loop_count, last_path, updated_at)
            VALUES(?1, ?2, ?3, ?4)
            ON CONFLICT(content_hash) DO UPDATE SET
                loop_count=?2, last_path=?3, updated_at=?4;
            """
        ) { stmt in
            Self.bind(stmt, 1, hash)
            sqlite3_bind_int64(stmt, 2, Int64(count))
            Self.bind(stmt, 3, url.path)
            sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
        }
    }

    // MARK: - Per-song standard override

    /// The remembered standard for `url`, or nil when the song follows the
    /// global lock / auto-detection.
    public func standardOverride(for url: URL) -> MIDIStandard? {
        guard let hash = try? fingerprint(of: url) else { return nil }
        return standardOverride(forHash: hash)
    }

    public func standardOverride(forHash hash: String) -> MIDIStandard? {
        lock.lock()
        defer { lock.unlock() }
        var raw: String?
        _ = try? query(
            "SELECT standard_override FROM song_prefs WHERE content_hash=?1;",
            bind: { Self.bind($0, 1, hash) }
        ) { stmt in
            if let text = sqlite3_column_text(stmt, 0) {
                raw = String(cString: text)
            }
        }
        return raw.flatMap(MIDIStandard.init(rawValue:))
    }

    /// Remembers (or with nil clears) the standard override of `url`.
    public func setStandardOverride(_ standard: MIDIStandard?, for url: URL) throws {
        let hash = try fingerprint(of: url)
        try setStandardOverride(standard, forHash: hash, path: url.path)
    }

    public func setStandardOverride(
        _ standard: MIDIStandard?, forHash hash: String, path: String? = nil
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        try setStandardOverrideLocked(standard, hash: hash, path: path)
    }

    /// Batch write (one transaction) for the playlist context menu. Hashes are
    /// computed by the caller in the background; nothing is read here.
    public func setStandardOverrides(
        _ entries: [(hash: String, standard: MIDIStandard?, path: String?)]
    ) throws {
        guard !entries.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        try exec("BEGIN IMMEDIATE;")
        do {
            for entry in entries {
                try setStandardOverrideLocked(
                    entry.standard, hash: entry.hash, path: entry.path)
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    /// Overrides for `paths`, resolved with one JOIN against the cached
    /// fingerprints (no file reads, no hashing). Keys are normalised paths.
    public func standardOverridesByPath(_ paths: [String]) -> [String: MIDIStandard] {
        guard !paths.isEmpty else { return [:] }
        let wanted = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        lock.lock()
        defer { lock.unlock() }
        var result: [String: MIDIStandard] = [:]
        _ = try? query(
            """
            SELECT f.path, p.standard_override FROM file_fingerprints f
            JOIN song_prefs p ON p.content_hash = f.content_hash
            WHERE p.standard_override IS NOT NULL;
            """,
            bind: { _ in }
        ) { stmt in
            guard let pathText = sqlite3_column_text(stmt, 0),
                let raw = sqlite3_column_text(stmt, 1)
            else { return }
            let path = URL(fileURLWithPath: String(cString: pathText))
                .standardizedFileURL.path
            guard wanted.contains(path),
                let standard = MIDIStandard(rawValue: String(cString: raw))
            else { return }
            result[path] = standard
        }
        return result
    }

    // MARK: - Per-song playback source

    /// The remembered playback source for `url`, or nil when the song
    /// follows the current (global/session) backend selection. The value is
    /// a stable string ID: a `BackendID` raw value, or
    /// `"<backend>:<machineID>"` to pin a specific machine (MT-32 ROM set).
    public func playbackSource(for url: URL) -> String? {
        guard let hash = try? fingerprint(of: url) else { return nil }
        return playbackSource(forHash: hash)
    }

    public func playbackSource(forHash hash: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        var raw: String?
        _ = try? query(
            "SELECT playback_source FROM song_prefs WHERE content_hash=?1;",
            bind: { Self.bind($0, 1, hash) }
        ) { stmt in
            if let text = sqlite3_column_text(stmt, 0) {
                raw = String(cString: text)
            }
        }
        return Self.normalizedPlaybackSource(raw)
    }

    /// Remembers (or with nil/empty clears) the playback source of `url`.
    public func setPlaybackSource(_ value: String?, for url: URL) throws {
        let hash = try fingerprint(of: url)
        try setPlaybackSource(value, forHash: hash, path: url.path)
    }

    public func setPlaybackSource(
        _ value: String?, forHash hash: String, path: String? = nil
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        try setPlaybackSourceLocked(value, hash: hash, path: path)
    }

    /// Batch write (one transaction) for the playlist context menu. Hashes are
    /// computed by the caller in the background; nothing is read here.
    public func setPlaybackSources(
        _ entries: [(hash: String, playbackSource: String?, path: String?)]
    ) throws {
        guard !entries.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        try exec("BEGIN IMMEDIATE;")
        do {
            for entry in entries {
                try setPlaybackSourceLocked(
                    entry.playbackSource, hash: entry.hash, path: entry.path)
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    /// Playback sources for `paths`, resolved with one JOIN against the cached
    /// fingerprints (no file reads, no hashing). Keys are normalised paths.
    public func playbackSourcesByPath(_ paths: [String]) -> [String: String] {
        guard !paths.isEmpty else { return [:] }
        let wanted = Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        lock.lock()
        defer { lock.unlock() }
        var result: [String: String] = [:]
        _ = try? query(
            """
            SELECT f.path, p.playback_source FROM file_fingerprints f
            JOIN song_prefs p ON p.content_hash = f.content_hash
            WHERE p.playback_source IS NOT NULL;
            """,
            bind: { _ in }
        ) { stmt in
            guard let pathText = sqlite3_column_text(stmt, 0),
                let rawText = sqlite3_column_text(stmt, 1),
                let source = Self.normalizedPlaybackSource(String(cString: rawText))
            else { return }
            let path = URL(fileURLWithPath: String(cString: pathText))
                .standardizedFileURL.path
            guard wanted.contains(path) else { return }
            result[path] = source
        }
        return result
    }

    /// Number of songs that currently have a stored row (tests / diagnostics).
    public func rowCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return Int((try? queryDouble("SELECT COUNT(*) FROM song_prefs;") { _ in }) ?? 0)
    }

    public func userVersion() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return Int32((try? queryDouble("PRAGMA user_version;") { _ in }) ?? 0)
    }

    // MARK: - Hashing

    /// Streaming SHA-256 (hex), 1 MiB at a time.
    public static func sha256(of url: URL) throws -> String {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch {
            throw StoreError.unreadable(url.path)
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Schema

    private func migrate() throws {
        let current = Int32((try queryDouble("PRAGMA user_version;") { _ in }) ?? 0)
        if current < 1 {
            try exec(
                """
                CREATE TABLE IF NOT EXISTS song_prefs(
                    content_hash TEXT PRIMARY KEY NOT NULL,
                    tempo_scale REAL,
                    transpose INTEGER,
                    preferred_backend TEXT,
                    last_path TEXT,
                    updated_at REAL NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS file_fingerprints(
                    path TEXT PRIMARY KEY NOT NULL,
                    size INTEGER NOT NULL,
                    mtime REAL NOT NULL,
                    content_hash TEXT NOT NULL
                );
                """)
            try exec("PRAGMA user_version=1;")
        }
        if current < 2 {
            try exec("ALTER TABLE song_prefs ADD COLUMN standard_override TEXT;")
            try exec("PRAGMA user_version=2;")
        }
        if current < 3 {
            try exec(
                """
                BEGIN IMMEDIATE;
                ALTER TABLE song_prefs ADD COLUMN loop_count INTEGER;
                PRAGMA user_version=3;
                COMMIT;
                """)
        }
        if current < 4 {
            // `playback_source` supersedes the reserved v1 `preferred_backend`
            // column: copy any legacy value across, then clear the old column
            // so emptied rows can still be deleted.
            try exec(
                """
                BEGIN IMMEDIATE;
                ALTER TABLE song_prefs ADD COLUMN playback_source TEXT;
                UPDATE song_prefs SET playback_source=preferred_backend
                WHERE playback_source IS NULL AND preferred_backend IS NOT NULL;
                UPDATE song_prefs SET preferred_backend=NULL
                WHERE preferred_backend IS NOT NULL;
                PRAGMA user_version=4;
                COMMIT;
                """)
        }
    }

    // MARK: - Helpers (call with `lock` held unless noted)

    private func setStandardOverrideLocked(
        _ standard: MIDIStandard?, hash: String, path: String?
    ) throws {
        if let standard {
            try run(
                """
                INSERT INTO song_prefs(content_hash, standard_override, last_path, updated_at)
                VALUES(?1, ?2, ?3, ?4)
                ON CONFLICT(content_hash) DO UPDATE SET
                    standard_override=?2, last_path=COALESCE(?3, last_path), updated_at=?4;
                """
            ) { stmt in
                Self.bind(stmt, 1, hash)
                Self.bind(stmt, 2, standard.rawValue)
                if let path { Self.bind(stmt, 3, path) } else { sqlite3_bind_null(stmt, 3) }
                sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
            }
            return
        }
        try run(
            "UPDATE song_prefs SET standard_override=NULL, updated_at=?2 WHERE content_hash=?1;"
        ) {
            Self.bind($0, 1, hash)
            sqlite3_bind_double($0, 2, Date().timeIntervalSince1970)
        }
        try deleteEmptyRowLocked(hash: hash)
    }

    private func setPlaybackSourceLocked(
        _ value: String?, hash: String, path: String?
    ) throws {
        if let value = Self.normalizedPlaybackSource(value) {
            try run(
                """
                INSERT INTO song_prefs(content_hash, playback_source, last_path, updated_at)
                VALUES(?1, ?2, ?3, ?4)
                ON CONFLICT(content_hash) DO UPDATE SET
                    playback_source=?2, last_path=COALESCE(?3, last_path), updated_at=?4;
                """
            ) { stmt in
                Self.bind(stmt, 1, hash)
                Self.bind(stmt, 2, value)
                if let path { Self.bind(stmt, 3, path) } else { sqlite3_bind_null(stmt, 3) }
                sqlite3_bind_double(stmt, 4, Date().timeIntervalSince1970)
            }
            return
        }
        try run(
            "UPDATE song_prefs SET playback_source=NULL, updated_at=?2 WHERE content_hash=?1;"
        ) {
            Self.bind($0, 1, hash)
            sqlite3_bind_double($0, 2, Date().timeIntervalSince1970)
        }
        try deleteEmptyRowLocked(hash: hash)
    }

    private func clearTempoLocked(hash: String) throws {
        try run("UPDATE song_prefs SET tempo_scale=NULL, updated_at=?2 WHERE content_hash=?1;") {
            Self.bind($0, 1, hash)
            sqlite3_bind_double($0, 2, Date().timeIntervalSince1970)
        }
        try deleteEmptyRowLocked(hash: hash)
    }

    private func deleteEmptyRowLocked(hash: String) throws {
        try run(
            """
            DELETE FROM song_prefs WHERE content_hash=?1 AND tempo_scale IS NULL
                AND transpose IS NULL AND preferred_backend IS NULL
                AND standard_override IS NULL AND loop_count IS NULL
                AND playback_source IS NULL;
            """
        ) { Self.bind($0, 1, hash) }
    }

    private func cachedHash(path: String, size: Int64, mtime: Double) throws -> String? {
        var result: String?
        try query(
            "SELECT content_hash FROM file_fingerprints WHERE path=?1 AND size=?2 AND mtime=?3;",
            bind: {
                Self.bind($0, 1, path)
                sqlite3_bind_int64($0, 2, size)
                sqlite3_bind_double($0, 3, mtime)
            }
        ) { stmt in
            if let c = sqlite3_column_text(stmt, 0) { result = String(cString: c) }
        }
        return result
    }

    private func queryDouble(
        _ sql: String, bind: (OpaquePointer) -> Void
    ) throws -> Double? {
        var result: Double?
        try query(sql, bind: bind) { stmt in
            if sqlite3_column_type(stmt, 0) != SQLITE_NULL {
                result = sqlite3_column_double(stmt, 0)
            }
        }
        return result
    }

    private func query(
        _ sql: String, bind: (OpaquePointer) -> Void, row: (OpaquePointer) -> Void
    ) throws {
        guard db != nil else { throw StoreError.unavailable }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                row(stmt)
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private func run(_ sql: String, bind: (OpaquePointer) -> Void) throws {
        try query(sql, bind: bind) { _ in }
    }

    private func exec(_ sql: String) throws {
        guard db != nil else { throw StoreError.unavailable }
        var error: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(error)
            throw StoreError.sqlite(message)
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static func bind(_ stmt: OpaquePointer, _ index: Int32, _ text: String) {
        sqlite3_bind_text(stmt, index, text, -1, transient)
    }

    /// nil and empty both mean "no remembered playback source" (clear). A
    /// non-empty value is stored verbatim: the store treats the stable ID
    /// as opaque, so the caller owns its format (`BackendID.rawValue` or
    /// `"<backend>:<machineID>"`) and any parsing/fallback.
    private static func normalizedPlaybackSource(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
