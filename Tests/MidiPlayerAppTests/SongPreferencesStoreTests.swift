// SPDX-License-Identifier: GPL-3.0-or-later
// Per-song tempo memory: SQLite store (content-hash identity, cache, default
// clearing, persistence) and its PlayerViewModel wiring (auto-apply on load,
// 1.0x for unrecorded songs, debounced write that never misfiles a song).

import Foundation
import MidiEngineCore
import MidiEngineKit
@_spi(Testing) import MidiEngineKit
import SQLite3
import Testing

@testable import MidiPlayerAppKit

private func minimalMIDI(note: UInt8 = 60) -> Data {
    let track: [UInt8] = [0, 0x90, note, 90, 0x83, 0x60, 0x80, note, 0, 0, 0xff, 0x2f, 0]
    return Data(
        [
            0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
            0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
        ] + track)
}

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite(TraditionalChinese()) struct SongPreferencesStoreTests {
    @Test func tempoRoundTripAndDefaultClearsRow() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = dir.appendingPathComponent("a.mid")
        try minimalMIDI().write(to: song)
        let store = try SongPreferencesStore(url: nil)
        #expect(store.userVersion() == SongPreferencesStore.schemaVersion)
        #expect(store.tempoScale(for: song) == nil)
        try store.setTempoScale(1.5, for: song)
        #expect(store.tempoScale(for: song) == 1.5)
        #expect(store.rowCount() == 1)
        try store.setTempoScale(0.75, for: song)  // update, not a second row
        #expect(store.tempoScale(for: song) == 0.75 && store.rowCount() == 1)
        try store.setTempoScale(1.0, for: song)  // default: nothing to remember
        #expect(store.tempoScale(for: song) == nil && store.rowCount() == 0)
        try store.setTempoScale(2.0, for: song)
        try store.clearTempo(for: song)
        #expect(store.tempoScale(for: song) == nil && store.rowCount() == 0)
    }

    @Test func survivesReopenOnDisk() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = dir.appendingPathComponent("a.mid")
        try minimalMIDI().write(to: song)
        let dbURL = dir.appendingPathComponent("nested/prefs.sqlite")  // folder is created
        do {
            let store = try SongPreferencesStore(url: dbURL)
            try store.setTempoScale(1.25, for: song)
        }
        let reopened = try SongPreferencesStore(url: dbURL)
        #expect(reopened.tempoScale(for: song) == 1.25)
        #expect(reopened.userVersion() == SongPreferencesStore.schemaVersion)
    }

    @Test func identityFollowsContentNotPath() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = dir.appendingPathComponent("a.mid")
        try minimalMIDI().write(to: original)
        let store = try SongPreferencesStore(url: nil)
        try store.setTempoScale(1.75, for: original)
        // Renamed/moved copy with the same bytes: same song.
        let moved = dir.appendingPathComponent("renamed.mid")
        try FileManager.default.moveItem(at: original, to: moved)
        #expect(store.tempoScale(for: moved) == 1.75)
        // Different content at another path: a different song.
        let other = dir.appendingPathComponent("b.mid")
        try minimalMIDI(note: 64).write(to: other)
        #expect(store.tempoScale(for: other) == nil)
        // Unreadable file: no crash, nothing remembered.
        #expect(store.tempoScale(for: dir.appendingPathComponent("missing.mid")) == nil)
    }

    @Test func fingerprintCacheSkipsRehashWhenSizeAndMtimeMatch() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = dir.appendingPathComponent("a.mid")
        try minimalMIDI(note: 60).write(to: song)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)  // whole second: exact round trip
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: song.path)
        let store = try SongPreferencesStore(url: nil)
        let first = try store.fingerprint(of: song)
        #expect(first == (try SongPreferencesStore.sha256(of: song)))
        // Same size, different bytes, same mtime → the cached hash is trusted.
        try minimalMIDI(note: 61).write(to: song)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: song.path)
        #expect(try store.fingerprint(of: song) == first)
        // A real change (new mtime) is re-hashed.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 3600)], ofItemAtPath: song.path)
        #expect(try store.fingerprint(of: song) != first)
    }
}

@Suite(.serialized, TraditionalChinese()) struct SongTempoMemoryViewModelTests {
    @MainActor
    private final class Harness {
        let player: PlayerViewModel
        let store: SongPreferencesStore
        let root: URL
        private let suite: String
        private let pump: Task<Void, Never>

        init() throws {
            root = try tempDir()
            suite = "midi-tempo-memory-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            let settings = SettingsStore(defaults: defaults)
            let engine = MIDIPlayerEngine(
                soundFontProfile: settings.soundFontProfile(), startAudio: false)
            pump = Task.detached {
                while !Task.isCancelled {
                    engine.testHooks.pump(frames: 4096)
                    try? await Task.sleep(for: .milliseconds(2))
                }
            }
            store = try SongPreferencesStore(url: nil)
            player = PlayerViewModel(
                engine: engine, settings: settings,
                playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
                romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")),
                songPreferences: store)
        }

        func song(_ name: String, note: UInt8) throws -> URL {
            let url = root.appendingPathComponent(name)
            try minimalMIDI(note: note).write(to: url)
            return url
        }

        func tearDown() {
            pump.cancel()
            try? FileManager.default.removeItem(at: root)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
    }

    @Test @MainActor func songLoopCountRestoresWithoutLeakingToOtherSongs() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let vm = h.player
        let a = try h.song("a.mid", note: 60)
        let b = try h.song("b.mid", note: 64)
        await vm.load(url: a)
        try await vm.transport.setLoopMode(.count(7, fadeOutSeconds: 0))
        await vm.load(url: b)
        #expect(vm.transport.loopMode == .off)
        await vm.transport.toggleLoop()
        await vm.load(url: a)
        #expect(vm.transport.loopMode == .count(7, fadeOutSeconds: 0))
        try await vm.transport.setLoopMode(.off)
        await vm.load(url: b)
        #expect(vm.transport.loopMode == .infinite)
        await vm.load(url: a)
        #expect(vm.transport.loopMode == .off)
    }

    @Test @MainActor func rememberedTempoAppliesOnLoadAndNewSongStartsAtOne() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("a.mid", note: 60)
        let b = try h.song("b.mid", note: 64)
        await p.load(url: a)
        #expect(p.transport.tempoScale == 1.0 && !p.transport.tempoIsCustom)
        await p.transport.setTempo(1.5)
        #expect(p.transport.tempoIsCustom)
        p.transport.flushPendingTempoSave()
        #expect(h.store.tempoScale(for: a) == 1.5)
        await p.load(url: b)  // unrecorded song: back to 1.0x, not inherited
        #expect(p.transport.tempoScale == 1.0 && !p.transport.tempoIsCustom)
        await p.load(url: a)  // remembered song: speed comes back by itself
        #expect(p.transport.tempoScale == 1.5 && p.transport.tempoIsCustom)
    }

    @Test @MainActor func quickSongChangeDoesNotMisfileDebouncedWrite() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("a.mid", note: 60)
        let b = try h.song("b.mid", note: 64)
        await p.load(url: a)
        await p.transport.setTempo(0.75)  // debounce still pending…
        await p.load(url: b)  // …song changes: flushed to A, B untouched
        #expect(h.store.tempoScale(for: a) == 0.75)
        #expect(h.store.tempoScale(for: b) == nil)
        #expect(p.transport.tempoScale == 1.0)
        try await Task.sleep(for: .milliseconds(400))  // the old timer must not fire into B
        #expect(h.store.tempoScale(for: b) == nil && h.store.rowCount() == 1)
    }

    @Test @MainActor func rememberedStandardLoadsAndNewSongResets() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("a.mid", note: 60)
        let b = try h.song("b.mid", note: 64)
        try h.store.setStandardOverride(.gs, for: a)
        await p.load(url: a)
        #expect(p.transport.songStandardOverride == .gs)
        #expect(p.transport.effectiveStandardOverride == .gs)

        await p.transport.setSongStandard(.mt32)
        #expect(p.transport.songStandardOverride == .mt32 && p.transport.effectiveStandardOverride == .mt32)
        p.transport.flushPendingStandardSave()
        #expect(h.store.standardOverride(for: a) == .mt32)

        await p.load(url: b)  // unrecorded song: no override, not inherited
        #expect(p.transport.songStandardOverride == nil)
        #expect(p.transport.effectiveStandardOverride == p.transport.standardOverride)
        try await Task.sleep(for: .milliseconds(400))
        #expect(h.store.standardOverride(for: b) == nil)
        #expect(h.store.standardOverride(for: a) == .mt32)
    }

    @Test @MainActor func debouncedWriteLandsAndResetClearsMemory() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("a.mid", note: 60)
        await p.load(url: a)
        await p.transport.setTempo(1.25)
        await p.transport.setTempo(1.75)  // rapid changes collapse into one write
        try await Task.sleep(for: .milliseconds(500))
        #expect(h.store.tempoScale(for: a) == 1.75 && h.store.rowCount() == 1)
        await p.transport.resetTempoToDefault()
        #expect(p.transport.tempoScale == 1.0 && !p.transport.tempoIsCustom)
        p.transport.flushPendingTempoSave()
        #expect(h.store.tempoScale(for: a) == nil && h.store.rowCount() == 0)
    }
}

// MARK: - Per-song standard override (schema v2)

private func makeV1Database(
    at url: URL, rows: [(hash: String, tempo: Double, path: String, size: Int64, mtime: Double)]
) throws {
    var db: OpaquePointer?
    guard sqlite3_open(url.path, &db) == SQLITE_OK else {
        throw SongPreferencesStore.StoreError.sqlite("open failed")
    }
    defer { sqlite3_close(db) }
    var statements = """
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
        PRAGMA user_version=1;
        """
    for row in rows {
        statements += """
            INSERT INTO song_prefs(content_hash, tempo_scale, updated_at)
            VALUES('\(row.hash)', \(row.tempo), 0);
            INSERT INTO file_fingerprints(path, size, mtime, content_hash)
            VALUES('\(row.path)', \(row.size), \(row.mtime), '\(row.hash)');
            """
    }
    var error: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(db, statements, nil, nil, &error) == SQLITE_OK else {
        let message = error.map { String(cString: $0) } ?? "exec failed"
        sqlite3_free(error)
        throw SongPreferencesStore.StoreError.sqlite(message)
    }
}

@Suite(TraditionalChinese()) struct SongStandardPreferenceTests {
    @Test func v1DatabaseMigratesAndKeepsTempo() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = dir.appendingPathComponent("old.mid")
        try minimalMIDI().write(to: song)
        let hash = try SongPreferencesStore.sha256(of: song)
        let attrs = try FileManager.default.attributesOfItem(atPath: song.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let dbURL = dir.appendingPathComponent("old.sqlite")
        try makeV1Database(
            at: dbURL,
            rows: [(hash: hash, tempo: 1.5, path: song.path, size: size, mtime: mtime)])

        let store = try SongPreferencesStore(url: dbURL)
        #expect(store.userVersion() == SongPreferencesStore.schemaVersion)
        #expect(store.tempoScale(for: song) == 1.5)  // old tempo survives
        #expect(store.standardOverride(for: song) == nil)

        try store.setStandardOverride(.gs, for: song)
        #expect(store.standardOverride(for: song) == .gs)
        try store.setTempoScale(1.0, for: song)  // clear tempo only
        #expect(store.tempoScale(for: song) == nil)
        #expect(store.standardOverride(for: song) == .gs)
        #expect(store.rowCount() == 1)  // row stays for the standard
        try store.setStandardOverride(nil, for: song)
        #expect(store.standardOverride(for: song) == nil)
        #expect(store.rowCount() == 0)  // nothing left: row is removed
    }

    @Test func standardRoundTripAndClearingOnlyOneValue() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = dir.appendingPathComponent("a.mid")
        try minimalMIDI().write(to: song)
        let store = try SongPreferencesStore(url: nil)

        try store.setStandardOverride(.mt32, for: song)
        #expect(store.standardOverride(for: song) == .mt32)
        #expect(store.rowCount() == 1)
        try store.setStandardOverride(.xg, for: song)  // update, one row
        #expect(store.standardOverride(for: song) == .xg && store.rowCount() == 1)

        try store.setTempoScale(1.25, for: song)
        try store.setStandardOverride(nil, for: song)  // clear standard only
        #expect(store.standardOverride(for: song) == nil)
        #expect(store.tempoScale(for: song) == 1.25)
        #expect(store.rowCount() == 1)

        try store.setStandardOverride(.gm1, for: song)
        try store.setTempoScale(1.0, for: song)  // clear tempo only
        #expect(store.tempoScale(for: song) == nil)
        #expect(store.standardOverride(for: song) == .gm1)
        #expect(store.rowCount() == 1)
    }

    @Test func overridesByPathUsesCachedFingerprintsOnly() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.mid")
        let b = dir.appendingPathComponent("b.mid")
        try minimalMIDI(note: 60).write(to: a)
        try minimalMIDI(note: 64).write(to: b)
        let store = try SongPreferencesStore(url: nil)
        try store.setStandardOverride(.mt32, for: a)
        try store.setStandardOverride(.gs, for: b)

        let map = store.standardOverridesByPath([a.path, b.path])
        let keyA = URL(fileURLWithPath: a.path).standardizedFileURL.path
        let keyB = URL(fileURLWithPath: b.path).standardizedFileURL.path
        #expect(map[keyA] == .mt32)
        #expect(map[keyB] == .gs)

        // A path never hashed has no cached fingerprint: no row, no override.
        let ghost = dir.appendingPathComponent("ghost.mid")
        try minimalMIDI(note: 67).write(to: ghost)
        #expect(store.standardOverridesByPath([ghost.path]).isEmpty)
    }

    @Test func batchWriteIsOneTransaction() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.mid")
        let b = dir.appendingPathComponent("b.mid")
        try minimalMIDI(note: 60).write(to: a)
        try minimalMIDI(note: 64).write(to: b)
        let store = try SongPreferencesStore(url: nil)
        let hashA = try store.fingerprint(of: a)
        let hashB = try store.fingerprint(of: b)
        try store.setStandardOverrides([
            (hash: hashA, standard: .mt32, path: a.path),
            (hash: hashB, standard: .gm2, path: b.path),
        ])
        #expect(store.standardOverride(forHash: hashA) == .mt32)
        #expect(store.standardOverride(forHash: hashB) == .gm2)
        #expect(store.rowCount() == 2)
    }
}

// MARK: - Per-song loop mode (schema v3)

@Suite(TraditionalChinese()) struct SongLoopPreferenceTests {
    @Test func loopModesSurviveReopenAndFollowContent() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("prefs.sqlite")
        let a = dir.appendingPathComponent("a.mid")
        let b = dir.appendingPathComponent("b.mid")
        let moved = dir.appendingPathComponent("renamed.mid")
        try minimalMIDI().write(to: a)
        try minimalMIDI(note: 64).write(to: b)
        do {
            let store = try SongPreferencesStore(url: dbURL)
            #expect(store.loopMode(for: a) == nil)
            try store.setLoopMode(.infinite, for: a)
            #expect(store.loopMode(for: b) == nil)
            try store.setLoopMode(.count(1, fadeOutSeconds: 0), for: b)
        }
        try FileManager.default.moveItem(at: a, to: moved)
        let store = try SongPreferencesStore(url: dbURL)
        #expect(store.loopMode(for: moved) == .infinite)
        #expect(store.loopMode(for: b) == .count(1, fadeOutSeconds: 0))
        try store.setLoopMode(.count(3, fadeOutSeconds: 0), for: moved)
        #expect(store.loopMode(for: moved) == .count(3, fadeOutSeconds: 0))
        try store.setLoopMode(.off, for: moved)
        #expect(store.loopMode(for: moved) == nil && store.rowCount() == 1)
        #expect(store.loopMode(for: b) == .count(1, fadeOutSeconds: 0))
    }

    @Test func v2MigrationAndClearingKeepOtherPreferences() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("old.sqlite")
        let song = dir.appendingPathComponent("old.mid")
        try minimalMIDI().write(to: song)
        let hash = try SongPreferencesStore.sha256(of: song)
        try makeV1Database(at: dbURL, rows: [])
        do {
            var db: OpaquePointer?
            guard sqlite3_open(dbURL.path, &db) == SQLITE_OK else {
                throw SongPreferencesStore.StoreError.sqlite("open failed")
            }
            defer { sqlite3_close(db) }
            let sql = """
                ALTER TABLE song_prefs ADD COLUMN standard_override TEXT;
                INSERT INTO song_prefs(content_hash, tempo_scale, standard_override)
                VALUES('\(hash)', 1.5, 'gs');
                PRAGMA user_version=2;
                """
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        let store = try SongPreferencesStore(url: dbURL)
        #expect(store.userVersion() == SongPreferencesStore.schemaVersion)
        #expect(store.loopMode(for: song) == nil)
        try store.setLoopMode(.infinite, for: song)
        try store.setLoopMode(.off, for: song)
        #expect(store.loopMode(for: song) == nil)
        #expect(store.tempoScale(for: song) == 1.5)
        #expect(store.standardOverride(for: song) == .gs)

        try store.setLoopMode(.infinite, for: song)
        try store.clearTempo(for: song)
        try store.setStandardOverride(nil, for: song)
        #expect(store.loopMode(for: song) == .infinite)
        try store.setTempoScale(1.25, for: song)
        try store.setTempoScale(1.0, for: song)
        #expect(store.loopMode(for: song) == .infinite)
        try store.setLoopMode(.off, for: song)
        #expect(store.rowCount() == 0)
    }

    @Test func unsupportedCountsDoNotReplaceRememberedLoop() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = dir.appendingPathComponent("a.mid")
        try minimalMIDI().write(to: song)
        let store = try SongPreferencesStore(url: nil)
        try store.setLoopMode(.count(2, fadeOutSeconds: 0), for: song)
        #expect(throws: CocoaError.self) {
            try store.setLoopMode(.count(0, fadeOutSeconds: 0), for: song)
        }
        #expect(throws: CocoaError.self) {
            try store.setLoopMode(.count(3, fadeOutSeconds: 1), for: song)
        }
        #expect(store.loopMode(for: song) == .count(2, fadeOutSeconds: 0))
    }
}

// MARK: - Per-song playback source (schema v4)

@Suite(TraditionalChinese()) struct SongPlaybackSourcePreferenceTests {
    @Test func playbackSourceRoundTripAndClearingOnlyThatValue() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let song = dir.appendingPathComponent("a.mid")
        try minimalMIDI().write(to: song)
        let store = try SongPreferencesStore(url: nil)

        #expect(store.playbackSource(for: song) == nil)
        #expect(store.playbackSource(for: dir.appendingPathComponent("missing.mid")) == nil)
        try store.setPlaybackSource("mt32:mt32_1_07", for: song)
        #expect(store.playbackSource(for: song) == "mt32:mt32_1_07")
        #expect(store.rowCount() == 1)
        try store.setPlaybackSource("fluidsynth", for: song)  // update, one row
        #expect(store.playbackSource(for: song) == "fluidsynth" && store.rowCount() == 1)

        try store.setTempoScale(1.25, for: song)
        try store.setStandardOverride(.gs, for: song)
        try store.setLoopMode(.infinite, for: song)
        try store.setPlaybackSource(nil, for: song)  // clear playback source only
        #expect(store.playbackSource(for: song) == nil)
        #expect(store.tempoScale(for: song) == 1.25)
        #expect(store.standardOverride(for: song) == .gs)
        #expect(store.loopMode(for: song) == .infinite)
        #expect(store.rowCount() == 1)

        try store.setPlaybackSource("ymf262", for: song)
        try store.setTempoScale(1.0, for: song)  // clear tempo only
        try store.setStandardOverride(nil, for: song)  // clear standard only
        try store.setLoopMode(.off, for: song)  // clear loop only
        #expect(store.playbackSource(for: song) == "ymf262")
        #expect(store.rowCount() == 1)  // row stays for the playback source

        try store.setPlaybackSource("", for: song)  // empty also clears
        #expect(store.playbackSource(for: song) == nil && store.rowCount() == 0)
    }

    @Test func playbackSourceSurvivesReopenAndFollowsContent() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("prefs.sqlite")
        let a = dir.appendingPathComponent("a.mid")
        let b = dir.appendingPathComponent("b.mid")
        let moved = dir.appendingPathComponent("renamed.mid")
        try minimalMIDI().write(to: a)
        try minimalMIDI(note: 64).write(to: b)
        do {
            let store = try SongPreferencesStore(url: dbURL)
            try store.setPlaybackSource("mt32:cm32l_1_02", for: a)
            #expect(store.playbackSource(for: b) == nil)
        }
        try FileManager.default.moveItem(at: a, to: moved)
        let store = try SongPreferencesStore(url: dbURL)
        #expect(store.userVersion() == SongPreferencesStore.schemaVersion)
        #expect(store.playbackSource(for: moved) == "mt32:cm32l_1_02")
        #expect(store.playbackSource(for: b) == nil)
    }

    @Test func playbackSourcesByPathUsesCachedFingerprintsOnly() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.mid")
        let b = dir.appendingPathComponent("b.mid")
        try minimalMIDI(note: 60).write(to: a)
        try minimalMIDI(note: 64).write(to: b)
        let store = try SongPreferencesStore(url: nil)
        try store.setPlaybackSource("mt32:mt32_1_07", for: a)
        try store.setPlaybackSource("emu88", for: b)

        let map = store.playbackSourcesByPath([a.path, b.path])
        let keyA = URL(fileURLWithPath: a.path).standardizedFileURL.path
        let keyB = URL(fileURLWithPath: b.path).standardizedFileURL.path
        #expect(map[keyA] == "mt32:mt32_1_07")
        #expect(map[keyB] == "emu88")

        // A path never hashed has no cached fingerprint: no row, no source.
        let ghost = dir.appendingPathComponent("ghost.mid")
        try minimalMIDI(note: 67).write(to: ghost)
        #expect(store.playbackSourcesByPath([ghost.path]).isEmpty)
        #expect(store.playbackSourcesByPath([]).isEmpty)
    }

    @Test func batchWriteIsOneTransaction() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.mid")
        let b = dir.appendingPathComponent("b.mid")
        try minimalMIDI(note: 60).write(to: a)
        try minimalMIDI(note: 64).write(to: b)
        let store = try SongPreferencesStore(url: nil)
        let hashA = try store.fingerprint(of: a)
        let hashB = try store.fingerprint(of: b)
        try store.setPlaybackSources([
            (hash: hashA, playbackSource: "mt32:mt32_1_04", path: a.path),
            (hash: hashB, playbackSource: "fluidsynth", path: b.path),
        ])
        #expect(store.playbackSource(forHash: hashA) == "mt32:mt32_1_04")
        #expect(store.playbackSource(forHash: hashB) == "fluidsynth")
        #expect(store.rowCount() == 2)

        // A nil batch entry clears only that song's playback source.
        try store.setPlaybackSources([
            (hash: hashA, playbackSource: nil, path: a.path),
            (hash: hashB, playbackSource: "ymf262", path: b.path),
        ])
        #expect(store.playbackSource(forHash: hashA) == nil)
        #expect(store.playbackSource(forHash: hashB) == "ymf262")
        #expect(store.rowCount() == 1)
    }

    @Test func v3MigrationPreservesPreferencesAndCopiesPreferredBackend() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("old.sqlite")
        let song = dir.appendingPathComponent("old.mid")
        try minimalMIDI().write(to: song)
        let hash = try SongPreferencesStore.sha256(of: song)
        try makeV1Database(at: dbURL, rows: [])
        do {
            var db: OpaquePointer?
            guard sqlite3_open(dbURL.path, &db) == SQLITE_OK else {
                throw SongPreferencesStore.StoreError.sqlite("open failed")
            }
            defer { sqlite3_close(db) }
            let sql = """
                ALTER TABLE song_prefs ADD COLUMN standard_override TEXT;
                ALTER TABLE song_prefs ADD COLUMN loop_count INTEGER;
                INSERT INTO song_prefs(
                    content_hash, tempo_scale, standard_override, loop_count, preferred_backend)
                VALUES('\(hash)', 1.5, 'gs', 0, 'mt32:mt32_1_07');
                PRAGMA user_version=3;
                """
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        let store = try SongPreferencesStore(url: dbURL)
        #expect(store.userVersion() == SongPreferencesStore.schemaVersion)
        #expect(store.tempoScale(for: song) == 1.5)
        #expect(store.standardOverride(for: song) == .gs)
        #expect(store.loopMode(for: song) == .infinite)
        // Legacy `preferred_backend` becomes the playback source.
        #expect(store.playbackSource(for: song) == "mt32:mt32_1_07")

        try store.setPlaybackSource(nil, for: song)  // clear source only
        #expect(store.playbackSource(for: song) == nil)
        #expect(store.tempoScale(for: song) == 1.5)
        #expect(store.standardOverride(for: song) == .gs)
        #expect(store.loopMode(for: song) == .infinite)

        try store.setPlaybackSource("fluidsynth", for: song)
        try store.setTempoScale(1.0, for: song)
        try store.setStandardOverride(nil, for: song)
        try store.setLoopMode(.off, for: song)
        #expect(store.playbackSource(for: song) == "fluidsynth" && store.rowCount() == 1)
        try store.setPlaybackSource(nil, for: song)
        #expect(store.playbackSource(for: song) == nil && store.rowCount() == 0)
    }
}

@Suite(TraditionalChinese()) struct SongPreferencesDegradedTests {
    /// Degraded mode (no database): reads degrade to no-value, writes
    /// throw `StoreError.unavailable`, and nothing traps.
    @Test func degradedStoreFailsSoft() {
        let store = SongPreferencesStore(degraded: true)
        #expect(store.isDegraded)
        #expect(store.tempoScale(forHash: "deadbeef") == nil)
        #expect(store.standardOverride(forHash: "deadbeef") == nil)
        #expect(store.playbackSource(forHash: "deadbeef") == nil)
        #expect(store.playbackSourcesByPath(["/tmp/missing.mid"]).isEmpty)
        #expect(store.rowCount() == 0)
        #expect(store.userVersion() == 0)
        do {
            try store.setTempoScale(1.5, forHash: "deadbeef")
            Issue.record("degraded tempo write should throw")
        } catch let error as SongPreferencesStore.StoreError {
            #expect(error == .unavailable)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        do {
            try store.setStandardOverride(.gm1, forHash: "deadbeef")
            Issue.record("degraded standard write should throw")
        } catch let error as SongPreferencesStore.StoreError {
            #expect(error == .unavailable)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        do {
            try store.setPlaybackSource("mt32:mt32_1_07", forHash: "deadbeef")
            Issue.record("degraded playback source write should throw")
        } catch let error as SongPreferencesStore.StoreError {
            #expect(error == .unavailable)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        do {
            try store.setPlaybackSources([
                (hash: "deadbeef", playbackSource: "mt32:mt32_1_07", path: nil)
            ])
            Issue.record("degraded playback source batch write should throw")
        } catch let error as SongPreferencesStore.StoreError {
            #expect(error == .unavailable)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        // The normal in-memory path still opens a real (non-degraded) store.
        #expect(!SongPreferencesStore.inMemory().isDegraded)
    }

    /// sqlite errors surface as their message, not an enum reflection.
    @Test func storeErrorDescriptionsAreReadable() {
        #expect(
            SongPreferencesStore.StoreError.sqlite("disk I/O error").localizedDescription
                == "disk I/O error")
        #expect(
            SongPreferencesStore.StoreError.unavailable.localizedDescription
                == "歌曲設定儲存未啟用")
    }
}
