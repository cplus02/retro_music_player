// SPDX-License-Identifier: GPL-3.0-or-later
// Library index: paths-only registration, dedupe, background E29 preflight,
// index-only removal, and JSON persistence — without touching any engine.

import Foundation
import MidiEngineCore
import MidiEngineKit
import Testing

@testable import MidiPlayerAppKit

@Suite(TraditionalChinese()) @MainActor struct LibraryStoreTests {
    private func minimalMIDI() -> Data {
        let track: [UInt8] = [0, 0x90, 60, 90, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0]
        return Data(
            [
                0x4d, 0x54, 0x68, 0x64, 0, 0, 0, 6, 0, 0, 0, 1, 1, 0xe0,
                0x4d, 0x54, 0x72, 0x6b, 0, 0, 0, UInt8(track.count),
            ] + track)
    }

    private func makeMusicDir() throws -> URL {
        let music = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let album = music.appendingPathComponent("AlbumA")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        try minimalMIDI().write(to: music.appendingPathComponent("one.mid"))
        try minimalMIDI().write(to: album.appendingPathComponent("two.midi"))
        try Data("not music".utf8).write(to: music.appendingPathComponent("note.txt"))
        return music
    }

    private func makeLibraryDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func musicFileCount(_ music: URL) -> Int {
        (try? FileManager.default.contentsOfDirectory(
            at: music, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?.count ?? -1
    }

    @Test func addsOnlyPathsNeverCopies() throws {
        let music = try makeMusicDir()
        let store = LibraryStore(directory: try makeLibraryDir())
        #expect(store.add(urls: [music]) == 2)
        #expect(store.entries.count == 2)
        // The music folder is untouched: no copies, no sidecars.
        let sub = music.appendingPathComponent("AlbumA")
        #expect(musicFileCount(music) == 3)  // one.mid + note.txt + AlbumA
        #expect(musicFileCount(sub) == 1)  // two.midi only
        // The index itself lives in the library directory.
        #expect(
            FileManager.default.fileExists(
                atPath: store.directory.appendingPathComponent("library.json").path))
        // Folder names are captured for the 資料夾 page.
        #expect(Set(store.entries.map(\.folderName)) == Set([music.lastPathComponent, "AlbumA"]))
    }

    /// 待播清單項目建立時沒有時長；背景掃描完成後，durationLookup 要能依路徑補上。
    @Test func durationLookupFillsQueueItemsAfterInspection() async throws {
        let music = try makeMusicDir()
        let store = LibraryStore(
            directory: try makeLibraryDir(),
            inspector: { url in
                SongMetadata(
                    title: url.lastPathComponent, url: url, formatDescription: "SMF Type 0",
                    container: .smf,
                    durationSeconds: 83, segmentCount: 1, trackCount: 1, standards: [.gm1])
            })
        let file = music.appendingPathComponent("one.mid")
        let queueItem = PlaylistItem(title: "one", bookmark: Data(), fallbackPath: file.path)
        #expect(queueItem.durationSec == nil)
        store.add(urls: [music])
        #expect(await store.waitForInspection())
        #expect(store.durationLookup()(queueItem) == 83)
        let stranger = PlaylistItem(title: "x", bookmark: Data(), fallbackPath: "/no/such.mid")
        #expect(store.durationLookup()(stranger) == nil)
    }

    /// v3 rows (inspected, no segmentCount recorded) are rescanned after the
    /// version bump to 4, so segmentCountLookup learns their segment counts.
    @Test func inspectorVersion3RowsRescanAndLearnSegmentCount() async throws {
        let music = try makeMusicDir()
        let dir = try makeLibraryDir()
        let file = music.appendingPathComponent("one.mid")
        let item = PlaylistItem(
            id: UUID(), title: "one.mid", bookmark: Data(), fallbackPath: file.path,
            durationSec: 12.5)
        let entry = LibraryEntry(
            item: item, folderName: music.lastPathComponent,
            durationSeconds: 12.5, inspected: true)
        #expect(entry.segmentCount == nil)
        struct LibraryFileV3: Codable {
            var schemaVersion = 1
            var inspectorVersion = 3
            var entries: [LibraryEntry]
        }
        let data = try JSONEncoder().encode(LibraryFileV3(entries: [entry]))
        try data.write(to: dir.appendingPathComponent("library.json"))
        let store = LibraryStore(
            directory: dir,
            inspector: { url in
                SongMetadata(
                    title: url.lastPathComponent, url: url, formatDescription: "SMF Type 0",
                    container: .smf,
                    durationSeconds: 12.5, segmentCount: 7, trackCount: 1, standards: [.gm1])
            },
            persists: true)
        #expect(store.entries.first?.inspected == false)
        #expect(await store.waitForInspection())
        #expect(store.segmentCountLookup()(item) == 7)
        #expect(store.segmentCount(forPath: file.path) == 7)
    }

    @Test func deduplicatesByNormalizedPath() throws {
        let music = try makeMusicDir()
        let store = LibraryStore(directory: try makeLibraryDir())
        #expect(store.add(urls: [music]) == 2)
        #expect(store.add(urls: [music]) == 0)
        #expect(store.entries.count == 2)
        let single = music.appendingPathComponent("one.mid")
        #expect(store.add(urls: [single]) == 0)
        #expect(store.entries.count == 2)
    }

    @Test func backgroundInspectFillsDurationAndStandards() async throws {
        let music = try makeMusicDir()
        let store = LibraryStore(directory: try makeLibraryDir())
        store.add(urls: [music])
        #expect(await store.waitForInspection())
        #expect(store.entries.allSatisfy { $0.inspected })
        for entry in store.entries {
            #expect((entry.durationSeconds ?? 0) > 0)
            #expect(!(entry.formatDescription?.isEmpty ?? true))
            #expect(!entry.standards.isEmpty)
        }
    }

    @Test func inspectLeavesEngineAlone() async throws {
        let music = try makeMusicDir()
        let store = LibraryStore(directory: try makeLibraryDir())
        let suite = "midi-library-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let engine = MIDIPlayerEngine(
            soundFontProfile: settings.soundFontProfile(), startAudio: false)
        let player = PlayerViewModel(
            engine: engine, settings: settings,
            playlistStore: PlaylistStore(
                baseDirectory: store.directory.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(
                directory: store.directory.appendingPathComponent("roms")),
            library: store)
        store.add(urls: [music])
        #expect(await store.waitForInspection())
        // The static preflight parsed the files; no engine ever loaded them.
        #expect(player.transport.playbackState == .idle)
        #expect(player.songMetadata == nil)
        #expect(player.displaySeconds == 0)
        #expect(player.library.entries.count == 2)
    }

    @Test func removeKeepsFilesOnDisk() async throws {
        let music = try makeMusicDir()
        let one = music.appendingPathComponent("one.mid")
        let store = LibraryStore(directory: try makeLibraryDir())
        store.add(urls: [music])
        #expect(await store.waitForInspection())
        store.remove(ids: Set(store.entries.map(\.id)))
        #expect(store.entries.isEmpty)
        #expect(FileManager.default.fileExists(atPath: one.path))
        #expect(
            FileManager.default.fileExists(
                atPath: music.appendingPathComponent("AlbumA/two.midi").path))
        // Removal persists.
        let reloaded = LibraryStore(directory: store.directory)
        #expect(reloaded.entries.isEmpty)
    }

    @Test func persistsAcrossLaunches() async throws {
        let music = try makeMusicDir()
        let dir = try makeLibraryDir()
        let store = LibraryStore(directory: dir)
        store.add(urls: [music])
        #expect(await store.waitForInspection())
        let reloaded = LibraryStore(directory: dir)
        #expect(reloaded.entries.count == 2)
        #expect(Set(reloaded.entries.map(\.id)) == Set(store.entries.map(\.id)))
        #expect(reloaded.entries.allSatisfy { $0.inspected })
        #expect(reloaded.entries.allSatisfy { ($0.durationSeconds ?? 0) > 0 })
        #expect(reloaded.entries.allSatisfy { !$0.standards.isEmpty })
    }

    /// Regression (architecture review P0 #1): a view model built around an
    /// injected engine used to default to the user's real library index, so
    /// every test load filed its temp file under the real library.json.
    @Test func headlessViewModelNeverPersistsTheRealLibrary() throws {
        let realLibrary = LibraryStore.defaultDirectory().appendingPathComponent("library.json")
        let before = try? Data(contentsOf: realLibrary)
        let root = try makeLibraryDir()
        let suite = "midi-library-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let player = PlayerViewModel(
            engine: MIDIPlayerEngine(
                soundFontProfile: settings.soundFontProfile(), startAudio: false),
            settings: settings,
            playlistStore: PlaylistStore(
                baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        player.library.add(urls: [try makeMusicDir()])
        #expect(player.library.entries.count == 2)
        let after = try? Data(contentsOf: realLibrary)
        #expect(after == before)
    }

    /// A failed index write must be recorded, not silently swallowed:
    /// making the library directory read-only forces `save()` to fail.
    @Test func saveFailureIsRecordedInsteadOfSwallowed() throws {
        let dir = try makeLibraryDir()
        let store = LibraryStore(directory: dir)
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        store.add(urls: [try makeMusicDir()])
        #expect(store.entries.count == 2)
        #expect(store.health.lastErrorBySource[.library] != nil)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        store.add(urls: [try makeMusicDir()])
        #expect(store.health.lastErrorBySource[.library] == nil)
    }

    /// A recorded persistence failure surfaces as a toast through the
    /// view model's health observation (persistence design P3).
    @Test func persistenceFailureToastsThroughHealth() async throws {
        let root = try makeLibraryDir()
        let suite = "midi-persist-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let player = PlayerViewModel(
            engine: MIDIPlayerEngine(
                soundFontProfile: settings.soundFontProfile(), startAudio: false),
            settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
        let dir = try makeLibraryDir()
        let store = LibraryStore(directory: dir, health: player.persistenceHealth)
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        store.add(urls: [try makeMusicDir()])
        // Observation hops through a Task; poll briefly for the toast.
        var shown = false
        for _ in 0..<40 where !shown {
            shown = player.toasts.toasts.contains { $0.text.contains("儲存失敗") }
            if !shown { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(shown)
    }

    /// A degraded preferences store (no database) is announced once at
    /// launch, synchronously during init.
    @Test func degradedPreferencesToastAtLaunch() throws {
        let root = try makeLibraryDir()
        let suite = "midi-degraded-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let player = PlayerViewModel(
            engine: MIDIPlayerEngine(
                soundFontProfile: settings.soundFontProfile(), startAudio: false),
            settings: settings,
            playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
            romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")),
            songPreferences: SongPreferencesStore(degraded: true))
        #expect(player.songPreferences.isDegraded)
        #expect(player.toasts.toasts.contains { $0.text.contains("無法儲存") })
    }

    /// The view model must deallocate after release: stream tasks hold it
    /// weakly per item (a top-level `guard let self` used to form a cycle
    /// through the stored tasks) and deinit cancels them.
    @Test func viewModelDeallocatesAfterRelease() async throws {
        let root = try makeLibraryDir()
        let suite = "midi-dealloc-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        weak var weakPlayer: PlayerViewModel?
        do {
            let player = PlayerViewModel(
                engine: MIDIPlayerEngine(
                    soundFontProfile: settings.soundFontProfile(), startAudio: false),
                settings: settings,
                playlistStore: PlaylistStore(baseDirectory: root.appendingPathComponent("lists")),
                romLibrary: MT32ROMLibrary(directory: root.appendingPathComponent("roms")))
            weakPlayer = player
            // Let the stream tasks enter their loops before releasing.
            try await Task.sleep(for: .milliseconds(100))
        }
        for _ in 0..<40 where weakPlayer != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(weakPlayer == nil)
    }
}

extension LibraryStoreTests {
    @Test func legacyUnidentifiedLibrary() async throws {
        let dir = try makeLibraryDir()
        let store = LibraryStore(directory: dir)
        store.add(urls: [try makeMusicDir()])
        #expect(await store.waitForInspection())
        let url = dir.appendingPathComponent("library.json")
        var file = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var entries = try #require(file["entries"] as? [[String: Any]])
        var item = try #require(entries[0]["item"] as? [String: Any])
        item["standard"] = "待辨識"
        entries[0]["item"] = item
        entries[0]["standards"] = [String]()
        file["entries"] = entries
        try JSONSerialization.data(withJSONObject: file).write(to: url)
        let loaded = LibraryStore(directory: dir)
        let entry = try #require(loaded.entries.first)
        #expect(entry.item.standard == nil)
        #expect(entry.primaryStandardLabel == "待辨識")
    }

    // MARK: - Resolution cache (P1: main thread never resolves bookmarks)

    private final class ResolveCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var _total = 0
        private var _main = 0
        func record() {
            lock.lock()
            _total += 1
            if Thread.isMainThread { _main += 1 }
            lock.unlock()
        }
        func reset() {
            lock.lock()
            _total = 0
            _main = 0
            lock.unlock()
        }
        var total: Int {
            lock.lock()
            defer { lock.unlock() }
            return _total
        }
        var mainThread: Int {
            lock.lock()
            defer { lock.unlock() }
            return _main
        }
    }

    /// Fixture covering: moved file (second key), duplicate fallback rows,
    /// missing file, unscanned row, and a resolved-key collision.
    private func makeEquivalenceFixture() throws -> (store: LibraryStore, movedPath: String) {
        let root = try makeLibraryDir()
        let dirA = root.appendingPathComponent("A", isDirectory: true)
        let dirB = root.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let fileA = dirA.appendingPathComponent("a.mid")
        let fileMoved = dirB.appendingPathComponent("moved.mid")
        let fileC = dirA.appendingPathComponent("c.mid")
        let fileD = dirA.appendingPathComponent("d.mid")
        let fileUnscanned = dirA.appendingPathComponent("unscanned.mid")
        for url in [fileA, fileMoved, fileC, fileD, fileUnscanned] {
            try minimalMIDI().write(to: url)
        }
        let bookmarkA = try BookmarkResolver.makeBookmark(for: fileA)
        let bookmarkMoved = try BookmarkResolver.makeBookmark(for: fileMoved)
        let bookmarkC = try BookmarkResolver.makeBookmark(for: fileC)
        func entry(
            _ fallback: URL, _ bookmark: Data, _ sec: Double?, _ seg: Int?, _ inspected: Bool
        ) -> LibraryEntry {
            LibraryEntry(
                item: PlaylistItem(
                    title: fallback.lastPathComponent, bookmark: bookmark,
                    fallbackPath: fallback.path),
                folderName: root.lastPathComponent,
                durationSeconds: sec, segmentCount: seg, inspected: inspected)
        }
        let entries = [
            entry(fileA, bookmarkA, 10, 1, true),
            entry(fileA, bookmarkA, 20, 2, true),  // duplicate fallback: wins
            entry(dirA.appendingPathComponent("moved.mid"), bookmarkMoved, 30, 0, true),
            entry(dirA.appendingPathComponent("gone.mid"), Data(), 40, 3, true),
            entry(fileUnscanned, Data(), nil, nil, false),
            entry(fileC, bookmarkC, 50, 1, true),
            entry(fileD, bookmarkA, 60, 1, true),  // resolved key collides with A's
        ]
        struct FixtureFile: Codable {
            var schemaVersion = 1
            var inspectorVersion = 4
            var entries: [LibraryEntry]
        }
        let libDir = root.appendingPathComponent("lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(FixtureFile(entries: entries))
            .write(to: libDir.appendingPathComponent("library.json"))
        let store = LibraryStore(
            directory: libDir,
            inspector: { url in
                if url.lastPathComponent == "unscanned.mid" {
                    throw NSError(domain: "bench", code: 1)
                }
                return SongMetadata(
                    title: url.lastPathComponent, url: url,
                    formatDescription: "SMF Type 1", container: .smf,
                    durationSeconds: 99, segmentCount: 9, trackCount: 1, standards: [.gm1])
            },
            persists: true)
        return (store, fileMoved.path)
    }

    /// Reference implementation of the PRE-P1 tables (resolve-everything).
    private func referenceTables(_ entries: [LibraryEntry]) -> (
        durations: [String: Double], segments: [String: Int], byPath: [String: UUID],
        known: Set<String>
    ) {
        var durations: [String: Double] = [:]
        var segments: [String: Int] = [:]
        for entry in entries where entry.inspected {
            let key = LibraryStore.normalizedKey(entry.item.fallbackPath)
            if let sec = entry.durationSeconds, sec.isFinite, sec >= 0 { durations[key] = sec }
            if let count = entry.segmentCount { segments[key] = count }
        }
        for entry in entries where entry.inspected {
            let sec = entry.durationSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            guard sec != nil || entry.segmentCount != nil else { continue }
            if let url = BookmarkResolver.resolve(entry.item).url {
                let key = LibraryStore.normalizedKey(url.path)
                if let sec, durations[key] == nil { durations[key] = sec }
                if let count = entry.segmentCount, segments[key] == nil { segments[key] = count }
            }
        }
        var byPath: [String: UUID] = [:]
        for entry in entries {
            byPath[LibraryStore.normalizedKey(entry.item.fallbackPath)] = entry.id
        }
        for entry in entries {
            if let url = BookmarkResolver.resolve(entry.item).url {
                let key = LibraryStore.normalizedKey(url.path)
                if byPath[key] == nil { byPath[key] = entry.id }
            }
        }
        var known = Set<String>()
        for entry in entries {
            known.insert(LibraryStore.normalizedKey(entry.item.fallbackPath))
            if let url = BookmarkResolver.resolve(entry.item).url {
                known.insert(LibraryStore.normalizedKey(url.path))
            }
        }
        return (durations, segments, byPath, known)
    }

    @Test func resolutionCacheMatchesImmediateResolveReference() async throws {
        let (store, movedPath) = try makeEquivalenceFixture()
        #expect(await store.waitForResolutionRefresh())
        let ref = referenceTables(store.entries)
        for (key, value) in ref.durations {
            #expect(store.duration(forPath: key) == value)
        }
        for (key, value) in ref.segments {
            #expect(store.segmentCount(forPath: key) == value)
        }
        #expect(store.duration(forPath: "/nonexistent/bogus.mid") == nil)
        #expect(store.segmentCount(forPath: "/nonexistent/bogus.mid") == nil)
        #expect(store.duration(forPath: movedPath) == 30)
        #expect(store.segmentCount(forPath: movedPath) == 0)
        let byPath = store.entriesByNormalizedPath().mapValues(\.id)
        #expect(byPath == ref.byPath)
        #expect(store.knownPaths() == ref.known)
    }

    @Test func mainThreadLookupsNeverResolveBookmarks() async throws {
        let (store, _) = try makeEquivalenceFixture()
        let counter = ResolveCounter()
        store.resolveBookmarkAction = { item in
            counter.record()
            return BookmarkResolver.resolve(item)
        }
        store.refreshMissingAsync()
        #expect(await store.waitForResolutionRefresh())
        counter.reset()
        _ = store.durationLookup()
        _ = store.segmentCountLookup()
        _ = store.entriesByNormalizedPath()
        _ = store.knownPaths()
        #expect(counter.total == 0)
        #expect(counter.mainThread == 0)
    }

    @Test func resolutionRefreshLandsMovedFileSecondKey() async throws {
        let (store, _) = try makeEquivalenceFixture()
        #expect(await store.waitForResolutionRefresh())
        // Entry "A" (duration 10) starts at its fallback path; move the real
        // file, then a foreground refresh must land the new resolved key.
        let entryA = try #require(store.entries.first { $0.durationSeconds == 10 })
        let newURL = URL(fileURLWithPath: entryA.item.fallbackPath)
            .deletingLastPathComponent().appendingPathComponent("relocated.mid")
        try FileManager.default.moveItem(
            at: URL(fileURLWithPath: entryA.item.fallbackPath), to: newURL)
        let revisionBefore = store.revision
        store.refreshMissingAsync()
        #expect(await store.waitForResolutionRefresh())
        #expect(store.revision > revisionBefore)
        #expect(store.duration(forPath: newURL.path) == 10)
        #expect(store.segmentCount(forPath: newURL.path) == 1)
    }

    /// Batch-4 F1 at the App layer: a file the inspector rejects with
    /// invalidMIDIFormat (SMPTE ticksPerFrame 0) stays uninspected/
    /// unplayable and does not stop the scan of later entries.
    @Test func rejectedFileStaysUnplayableAndScanContinues() async throws {
        let music = try makeMusicDir()
        let bad = music.appendingPathComponent("fuzz-smpte-zero-ticks-per-frame.mid")
        try Data(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .appendingPathComponent(
                    "../MidiEngineKitTests/Fixtures/fuzz-smpte-zero-ticks-per-frame.mid")
        )
        .write(to: bad)
        let good = music.appendingPathComponent("good.mid")
        try minimalMIDI().write(to: good)
        let store = LibraryStore(
            directory: try makeLibraryDir(),
            inspector: { url in
                if url.lastPathComponent.hasPrefix("fuzz-smpte") {
                    throw EngineError.invalidMIDIFormat("SMPTE ticks per frame 0")
                }
                return SongMetadata(
                    title: url.lastPathComponent, url: url,
                    formatDescription: "SMF Type 0", container: .smf,
                    durationSeconds: 12.5, segmentCount: 1, trackCount: 1, standards: [.gm1])
            },
            persists: false)
        store.add(urls: [bad, good])
        // Poll the good entry only: the rejected one never becomes inspected,
        // so waitForInspection (all entries) would time out by design.
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if store.entries.first(where: { $0.item.fallbackPath == good.path })?.inspected == true
            {
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(
            store.entries.first(where: { $0.item.fallbackPath == good.path })?.inspected == true)
        #expect(
            store.entries.first(where: { $0.item.fallbackPath == bad.path })?.inspected == false)
        #expect(store.duration(forPath: bad.path) == nil)
        #expect(store.segmentCount(forPath: bad.path) == nil)
        #expect(store.duration(forPath: good.path) == 12.5)
    }

    /// Batch-4 F3 at the App layer with the REAL inspector: the synthesized
    /// PLAY5 pitch-code-15 fixture is rejected by inspectSong, stays
    /// uninspected, and the scan continues with the next file.
    @Test func play5PitchCode15FixtureStaysUnplayableAndScanContinues() async throws {
        let music = try makeMusicDir()
        let bad = music.appendingPathComponent("fuzz-play5-note-code-15.mid")
        try Data(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .appendingPathComponent(
                    "../MidiEngineCoreTests/Fixtures/fuzz-play5-note-code-15.mid")
        )
        .write(to: bad)
        let good = music.appendingPathComponent("good.mid")
        try minimalMIDI().write(to: good)
        let store = LibraryStore(directory: try makeLibraryDir(), persists: false)
        store.add(urls: [bad, good])
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if store.entries.first(where: { $0.item.fallbackPath == good.path })?.inspected == true
            {
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(
            store.entries.first(where: { $0.item.fallbackPath == good.path })?.inspected == true)
        #expect(
            store.entries.first(where: { $0.item.fallbackPath == bad.path })?.inspected == false)
        #expect(store.duration(forPath: bad.path) == nil)
    }
}
