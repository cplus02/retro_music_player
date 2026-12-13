// SPDX-License-Identifier: GPL-3.0-or-later
// Per-song tempo memory: SQLite store (content-hash identity, cache, default
// clearing, persistence) and its PlayerViewModel wiring (auto-apply on load,
// 1.0x for unrecorded songs, debounced write that never misfiles a song).

import Foundation
import MidiEngineCore
import MidiEngineKit
@testable import MidiPlayerAppKit
import Testing

private func minimalMIDI(note: UInt8 = 60) -> Data {
    let track: [UInt8] = [0, 0x90, note, 90, 0x83, 0x60, 0x80, note, 0, 0, 0xff, 0x2f, 0]
    return Data([0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                 0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count)] + track)
}

private func tempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite struct SongPreferencesStoreTests {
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

@Suite(.serialized) struct SongTempoMemoryViewModelTests {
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
            let engine = MIDIPlayerEngine(soundFontProfile: settings.soundFontProfile(), startAudio: false)
            pump = Task.detached {
                while !Task.isCancelled {
                    engine.pumpForTesting(frames: 4096)
                    try? await Task.sleep(for: .milliseconds(2))
                }
            }
            store = try SongPreferencesStore(url: nil)
            player = PlayerViewModel(engine: engine, settings: settings,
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

    @Test @MainActor func rememberedTempoAppliesOnLoadAndNewSongStartsAtOne() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("a.mid", note: 60)
        let b = try h.song("b.mid", note: 64)
        await p.load(url: a)
        #expect(p.tempoScale == 1.0 && !p.tempoIsCustom)
        await p.setTempo(1.5)
        #expect(p.tempoIsCustom)
        p.flushPendingTempoSave()
        #expect(h.store.tempoScale(for: a) == 1.5)
        await p.load(url: b)  // unrecorded song: back to 1.0x, not inherited
        #expect(p.tempoScale == 1.0 && !p.tempoIsCustom)
        await p.load(url: a)  // remembered song: speed comes back by itself
        #expect(p.tempoScale == 1.5 && p.tempoIsCustom)
    }

    @Test @MainActor func quickSongChangeDoesNotMisfileDebouncedWrite() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("a.mid", note: 60)
        let b = try h.song("b.mid", note: 64)
        await p.load(url: a)
        await p.setTempo(0.75)  // debounce still pending…
        await p.load(url: b)  // …song changes: flushed to A, B untouched
        #expect(h.store.tempoScale(for: a) == 0.75)
        #expect(h.store.tempoScale(for: b) == nil)
        #expect(p.tempoScale == 1.0)
        try await Task.sleep(for: .milliseconds(400))  // the old timer must not fire into B
        #expect(h.store.tempoScale(for: b) == nil && h.store.rowCount() == 1)
    }

    @Test @MainActor func debouncedWriteLandsAndResetClearsMemory() async throws {
        let h = try Harness()
        defer { h.tearDown() }
        let p = h.player
        let a = try h.song("a.mid", note: 60)
        await p.load(url: a)
        await p.setTempo(1.25)
        await p.setTempo(1.75)  // rapid changes collapse into one write
        try await Task.sleep(for: .milliseconds(500))
        #expect(h.store.tempoScale(for: a) == 1.75 && h.store.rowCount() == 1)
        await p.resetTempoToDefault()
        #expect(p.tempoScale == 1.0 && !p.tempoIsCustom)
        p.flushPendingTempoSave()
        #expect(h.store.tempoScale(for: a) == nil && h.store.rowCount() == 0)
    }
}
